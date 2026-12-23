// Page rules, selections, rewriting, recovery and scale, against a synthetic native host.
// Host access is granted in a temporary copy of the extension because Chrome's permission prompt cannot be automated.
const {chromium} = require(process.env.PATTER_PLAYWRIGHT || "playwright-core");
const fs = require("node:fs"), path = require("node:path"), os = require("node:os"), http = require("node:http"), assert = require("node:assert/strict");
const id = "jaiikgpdodnpbamlkgbndjmgiblffmml";
const evidence = process.env.PATTER_CHROME_EVIDENCE && path.resolve(process.env.PATTER_CHROME_EVIDENCE);
const scratch = fs.mkdtempSync(path.join(os.tmpdir(),"patter-chrome-translation-"));
const profile = path.join(scratch,"profile"), log = path.join(scratch,"log"), broken = path.join(scratch,"broken");
const delay = ms => new Promise(r=>setTimeout(r,ms));
async function poll(check,label,ms=20000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { const value = await check(); if (value) return value; await delay(60); }
  throw Error("Timed out: " + label);
}
const entries = () => { try { return fs.readFileSync(log,"utf8").trim().split("\n").map(line=>JSON.parse(line)); } catch { return []; } };
const requested = () => entries().filter(m=>m.type === "texts").flatMap(m=>m.texts);
const note = "[data-patter-owned=translation]";
let context, server, tabIdNow;
(async()=>{
  const ext = path.join(scratch,"extension");
  fs.cpSync(path.resolve(__dirname,"../chrome"),ext,{recursive:true});
  const manifest = JSON.parse(fs.readFileSync(path.join(ext,"manifest.json"),"utf8"));
  assert.deepEqual(manifest.optional_host_permissions,["http://*/*","https://*/*"]); assert.equal(manifest.host_permissions,undefined);
  fs.writeFileSync(path.join(ext,"manifest.json"),JSON.stringify({...manifest,host_permissions:manifest.optional_host_permissions}));
  const native = path.join(scratch,"native");
  fs.writeFileSync(native,`#!/usr/bin/env python3
import sys, struct, json, os
r=sys.stdin.buffer
engine={"model":"fixture","provider":"Example","host":"api.example.com","exposure":"thirdParty"}
while True:
 h=r.read(4)
 if len(h)!=4: break
 m=json.loads(r.read(struct.unpack("<I",h)[0])); out={"id":m["id"]}
 open(${JSON.stringify(log)},"a").write(json.dumps(m)+"\\n")
 if m["type"] in ("open","info"): out.update(engine=engine,items=16,characters=3000,parallel=4,understood=[])
 if m["type"]=="texts":
  if any("échoue" in t for t in m["texts"]) and os.path.exists(${JSON.stringify(broken)}): out["error"]="Service unavailable"
  else: out["translations"]=["译:"+t for t in m["texts"]]
 if m["type"]=="selection": out.update(translation="译:"+m["text"].strip(),source="French",target=m["target"],engine=engine)
 b=json.dumps(out).encode();sys.stdout.buffer.write(struct.pack("<I",len(b))+b);sys.stdout.buffer.flush()
`);
  fs.chmodSync(native,0o755);
  const registration = path.join(profile,"NativeMessagingHosts/app.patter.chrome.json");
  fs.mkdirSync(path.dirname(registration),{recursive:true});
  fs.writeFileSync(registration,JSON.stringify({name:"app.patter.chrome",description:"QA",type:"stdio",path:native,allowed_origins:["chrome-extension://"+id+"/"]}));
  const big = '<!doctype html><html lang="fr"><meta charset="utf-8"><title>Grand</title><main>' + Array.from({length:12000},(_,i)=>
    `<section><h3>Chapitre ${i}</h3><div><p>Le lecteur numéro ${i} choisit un livre dans la grande salle.</p><ul><li><a href="#">Suite ${i}</a></li></ul></div></section>`).join("") + "</main></html>";
  server = http.createServer((req,res)=>{
    res.setHeader("Content-Type","text/html; charset=utf-8");
    if (req.url === "/big") return res.end(big);
    if (req.url === "/chinese") return res.end('<!doctype html><html lang="en"><meta charset="utf-8"><title>中文</title><main><p id="own">图书馆周五开放，欢迎大家来借书，也可以参加朗读会。</p></main></html>');
    if (req.url === "/frame") return res.end('<!doctype html><title>Frame</title><p>Parent</p><iframe src="/inner" width="500" height="200"></iframe>');
    if (req.url === "/inner") return res.end('<!doctype html><meta charset="utf-8"><p id="inside">Un texte dans un cadre.</p>');
    res.end(fs.readFileSync(path.join(__dirname,"translation-page.html")));
  });
  await new Promise(r=>server.listen(0,"127.0.0.1",r));
  const url = "http://127.0.0.1:" + server.address().port;
  context = await chromium.launchPersistentContext(profile,{executablePath:process.env.PATTER_CHROMIUM,channel:"chromium",headless:true,
    ignoreDefaultArgs:["--disable-extensions"],args:["--enable-unsafe-extension-debugging","--accept-lang=zh-CN,zh"],viewport:{width:1000,height:800}});
  const cdp = await context.browser().newBrowserCDPSession();
  assert.equal((await cdp.send("Extensions.loadUnpacked",{path:ext})).id,id);
  const worker = context.serviceWorkers()[0] || await context.waitForEvent("serviceworker");
  const page = await context.newPage();
  const tabId = () => worker.evaluate(async()=>(await chrome.tabs.query({active:true,lastFocusedWindow:true}))[0].id);
  const menu = (item,info={}) => worker.evaluate(async([item,info])=>{
    const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
    chrome.contextMenus.onClicked.dispatch({menuItemId:item,frameId:0,...info},tab);
  },[item,info]);
  const command = name => worker.evaluate(async name=>{
    const [tab] = await chrome.tabs.query({active:true,lastFocusedWindow:true});
    chrome.commands.onCommand.dispatch(name,tab);
  },name);
  const bubble = async(frame=0) => worker.evaluate(async([tab,frame])=>
    (await chrome.scripting.executeScript({target:{tabId:tab,frameIds:[frame]},func:()=>globalThis.patterSelection?.text() || ""}))[0].result,[await tabId(),frame]);

  // --- which parts of a page are translated ---
  fs.writeFileSync(broken,"");
  await page.goto(url + "/page"); await page.bringToFront();
  await menu("page");
  await page.locator("#intro " + note).waitFor({timeout:20000});
  await page.locator("#english " + note).waitFor();
  await page.locator("#loose " + note).waitFor();
  for (const selector of ["#chinese","#price","#address","#label","header"]) assert.equal(await page.locator(selector + " " + note).count(),0,selector);
  for (const text of ["图书馆周五开放，欢迎大家来借书。","1 299,00 €","https://example.com/bibliotheque","Se connecter","Horaires","Merci pour votre aide."]) assert.ok(!requested().includes(text),text);
  assert.equal(await page.locator("#intro " + note).getAttribute("lang"),"zh-Hans");
  console.log("PASS: a French page declared as English is recognized; Chinese, prices, addresses, labels and editors are left alone; loose text outside an article is found.");

  // --- a failing passage does not hold back others, and can be retried ---
  tabIdNow = await tabId();
  await poll(async()=>await worker.evaluate(tab=>chrome.action.getBadgeText({tabId:tab}),tabIdNow) === "文","failed passage settles");
  assert.equal(await page.locator("#failing " + note).count(),0);
  assert.ok(entries().filter(m=>m.type === "texts" && m.texts.some(t=>t.includes("échoue"))).slice(1).every(m=>m.texts.length === 1),"retries go alone");
  fs.rmSync(broken);
  await worker.evaluate(async tab=>{
    const [{result}] = await chrome.scripting.executeScript({target:{tabId:tab},func:()=>{ globalThis.patterReader.retry(); return true; }});
    return result;
  },tabIdNow);
  await page.locator("#failing " + note).waitFor();
  console.log("PASS: a passage the service rejects is retried alone, does not block the page, and succeeds on Try Again.");

  // --- same-document navigation, and content that arrives later ---
  await page.evaluate(()=>{ history.pushState({},"","/page/suite"); document.querySelector("main").insertAdjacentHTML("beforeend","<p id=late>Une nouvelle salle de lecture ouvre ses portes demain matin.</p>"); document.querySelector("#late").scrollIntoView(); });
  await page.locator("#late " + note).waitFor();
  assert.ok(await page.locator("#intro " + note).count(),"the translation survives a same-document navigation");
  const before = requested().length;
  await page.evaluate(()=>{ const p = document.querySelector("#late"); p.replaceChildren("Une nouvelle salle de lecture ouvre ses portes demain matin."); });
  await page.locator("#late " + note).waitFor();
  assert.equal(requested().length,before,"text rendered again by the site comes from memory");

  // --- an animated page neither loses nor repeats work ---
  await page.evaluate(()=>{ window.ticks = 0; window.timer = setInterval(()=>{ document.querySelector("main").style.setProperty("--tick",++window.ticks); document.body.classList.toggle("odd"); },16);
    document.querySelector("main").insertAdjacentHTML("afterbegin","<p id=moving>Les enfants écoutent une histoire pendant que la page bouge.</p>"); scrollTo(0,0); });
  await page.locator("#moving " + note).waitFor();
  await delay(1200);
  assert.equal(requested().filter(t=>t.startsWith("Les enfants")).length,1);
  await page.evaluate(()=>clearInterval(window.timer));
  console.log("PASS: translation follows same-document navigation and later content, reuses results, and stays stable while the site animates.");

  await menu("page");
  await page.locator(note).first().waitFor({state:"detached"});
  assert.equal(await page.locator("#intro").innerText(),"La bibliothèque ouvre vendredi matin et tous les lecteurs de la ville sont invités.");

  // --- selections ---
  await page.evaluate(()=>{ scrollTo(0,0); getSelection().selectAllChildren(document.querySelector("#intro")); });
  await menu("selection",{selectionText:"ignored when the page can be read"});
  await poll(async()=>(await bubble()).includes("译:La bibliothèque ouvre"),"selection bubble");
  assert.match(await bubble(),/api\.example\.com/,"the bubble names an outside service");
  assert.ok(await page.evaluate(()=>{ const r = document.querySelector("[data-patter-owned=selection]").getBoundingClientRect(), p = document.querySelector("#intro").getBoundingClientRect(); return r.top >= p.bottom && r.left >= 0 && r.right <= innerWidth && r.bottom <= innerHeight; }),"bubble sits below the selection, on screen");
  assert.equal(await page.evaluate(()=>document.querySelector("[data-patter-owned=selection]").shadowRoot),null,"the page cannot read the translation");
  if (evidence) { fs.mkdirSync(evidence,{recursive:true}); for (const scheme of ["light","dark"]) { await page.emulateMedia({colorScheme:scheme}); await page.screenshot({path:path.join(evidence,"selection-" + scheme + ".png")}); } await page.emulateMedia({colorScheme:"light"}); }
  await page.keyboard.press("Escape");
  await page.locator("[data-patter-owned=selection]").waitFor({state:"detached"});
  await page.evaluate(()=>getSelection().removeAllRanges());
  await command("translate-selection");
  await poll(async()=>/选中文字|Select some text/.test(await bubble()),"nothing selected");
  await page.mouse.click(5,790);
  await page.locator("[data-patter-owned=selection]").waitFor({state:"detached"});

  // --- rewriting in place ---
  await page.evaluate(()=>{ window.inputs = 0; const n = document.querySelector("#note"); n.addEventListener("input",()=>window.inputs++); n.focus(); n.select(); });
  await command("rewrite-selection");
  await poll(()=>page.evaluate(()=>document.querySelector("#note").value === "  译:Bonjour tout le monde.  "),"textarea rewritten, outer spaces kept");
  assert.ok(await page.evaluate(()=>window.inputs) >= 1,"the page hears an input event");
  await page.keyboard.press("Meta+z");
  await poll(()=>page.evaluate(()=>document.querySelector("#note").value === "  Bonjour tout le monde.  "),"one undo restores the original");
  await page.evaluate(()=>{ const e = document.querySelector("#editor"); e.focus(); getSelection().selectAllChildren(e); });
  await menu("rewrite");
  await poll(()=>page.evaluate(()=>document.querySelector("#editor").textContent === "译:Merci pour votre aide."),"contenteditable rewritten");
  await page.evaluate(()=>{ const n = document.querySelector("#locked"); n.focus(); n.select(); });
  await command("rewrite-selection");
  await poll(async()=>/不可编辑|can’t be edited/.test(await bubble()),"read-only field explained");
  assert.equal(await page.locator("#locked").inputValue(),"Lecture seule");
  await page.keyboard.press("Escape");
  console.log("PASS: selections open a bubble the page cannot read; rewriting fields and editors keeps spacing and undo; read-only fields are not touched.");

  // --- a selection inside a frame ---
  await page.goto(url + "/frame");
  const inner = await poll(()=>page.frames().find(f=>f.url().endsWith("/inner")),"inner frame");
  await inner.locator("#inside").evaluate(node=>{ window.focus(); getSelection().selectAllChildren(node); });
  await command("translate-selection");
  await inner.locator("[data-patter-owned=selection]").waitFor();
  assert.equal(await page.locator("[data-patter-owned=selection]").count(),0);

  // --- rules ---
  await worker.evaluate(()=>chrome.storage.local.set({always:["fr"],never:[]}));
  await page.goto(url + "/page");
  await page.locator("#intro " + note).waitFor();
  await page.goto(url + "/chinese"); await delay(900);
  assert.equal(await page.locator(note).count(),0,"a page already in the target language is not opened");
  await worker.evaluate(()=>chrome.storage.local.set({never:["127.0.0.1"]}));
  await page.goto(url + "/page"); await delay(900);
  assert.equal(await page.locator(note).count(),0,"excluded site");
  await worker.evaluate(()=>chrome.storage.local.set({always:[],never:[]}));
  console.log("PASS: pages open translated for a chosen language only, never on excluded sites.");

  // --- scale: 12,000 sections, 36,000 passages ---
  await page.goto(url + "/big");
  const session = await context.newCDPSession(page);
  await session.send("Performance.enable");
  const metrics = async()=>Object.fromEntries((await session.send("Performance.getMetrics")).metrics.map(m=>[m.name,m.value]));
  await page.evaluate(()=>{ window.longest = 0; new PerformanceObserver(list=>{ for (const e of list.getEntries()) window.longest = Math.max(window.longest,e.duration); }).observe({type:"longtask"}); });
  await delay(400);
  const start = await metrics(), sent = requested().length, began = Date.now();
  await menu("page");
  await page.locator("p " + note).first().waitFor();
  const first = Date.now() - began;
  await delay(3500);
  const end = await metrics(), used = requested().length - sent;
  const result = {elements:await page.evaluate(()=>document.querySelectorAll("*").length),firstTranslationMs:first,scriptMs:Math.round((end.ScriptDuration - start.ScriptDuration)*1000),
    layoutMs:Math.round((end.LayoutDuration - start.LayoutDuration + end.RecalcStyleDuration - start.RecalcStyleDuration)*1000),longestTaskMs:Math.round(await page.evaluate(()=>window.longest)),passagesSent:used};
  console.log("Large page",JSON.stringify(result));
  assert.ok(used > 5 && used < 120,"only text near the viewport is sent: " + used);
  await page.evaluate(()=>scrollTo(0,document.documentElement.scrollHeight));
  await poll(()=>page.evaluate(note=>[...document.querySelectorAll("section:last-child p " + note)].length === 1,note),"the end of the page after a jump");
  console.log("PASS: a page with " + result.elements + " elements translates what is visible and follows a jump to the end.");
})().catch(e=>{ console.error(e); process.exitCode = 1; }).finally(async()=>{ await context?.close(); server?.close(); fs.rmSync(scratch,{recursive:true,force:true}); });
