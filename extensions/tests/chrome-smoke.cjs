// Run with Chrome for Testing and Playwright Core. All content, registration,
// audio and the Chrome user profile are created in a temporary directory.
const {chromium}=require(process.env.PATTER_PLAYWRIGHT || "playwright-core");
const fs=require("node:fs"), path=require("node:path"), os=require("node:os"), http=require("node:http"), assert=require("node:assert/strict");
const {spawnSync}=require("node:child_process");
const checkReading=require("./reading-checks.cjs");
const realApp=process.env.PATTER_APP && path.resolve(process.env.PATTER_APP);
const evidence=process.env.PATTER_CHROME_EVIDENCE && path.resolve(process.env.PATTER_CHROME_EVIDENCE);
const ext=realApp ? path.join(realApp,"Contents/Resources/ChromeExtension") : path.resolve(__dirname,"../chrome");
const id="jaiikgpdodnpbamlkgbndjmgiblffmml";
const scratch=fs.mkdtempSync(path.join(os.tmpdir(),"patter-chrome-smoke-"));
const registration={name:"app.patter.chrome",description:"Patter QA",type:"stdio",allowed_origins:["chrome-extension://"+id+"/"]};
const profile=path.join(scratch,"profile");
const prefs=path.join(scratch,"Library/Application Support");
const manifest=path.join(prefs,"Google/Chrome/NativeMessagingHosts/app.patter.chrome.json");
function write(file,body) {fs.mkdirSync(path.dirname(file),{recursive:true});fs.writeFileSync(file,body);}
let context, server, desktopPID, servicePID, activeWorkers;
const sharedProbe=realApp && process.env.PATTER_SHARED_PROBE==="1";
function tone(hz) {
  const count=16000*3, b=Buffer.alloc(44+count*2);
  b.write("RIFF"); b.writeUInt32LE(b.length-8,4);b.write("WAVEfmt ",8);b.writeUInt32LE(16,16);b.writeUInt16LE(1,20);
  b.writeUInt16LE(1,22);b.writeUInt32LE(16000,24);b.writeUInt32LE(32000,28);b.writeUInt16LE(2,32);b.writeUInt16LE(16,34);
  b.write("data",36);b.writeUInt32LE(count*2,40);
  for(let i=0;i<count;i++)b.writeInt16LE(i<32000 ? Math.round(7000*Math.sin(2*Math.PI*hz*i/16000)) : 0,44+i*2);
  return b;
}
const delay=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function poll(fn,label,timeout=15000) {
  const end=Date.now()+timeout;
  while(Date.now()<end){const v=await fn();if(v)return v;await delay(100);}
  throw Error("Timed out: "+label);
}
(async()=>{
  if (realApp) {
    registration.path=path.join(realApp,"Contents/MacOS/Patter");
    const support=path.join(prefs,"Patter");fs.mkdirSync(support,{recursive:true});
    fs.symlinkSync(path.join(realApp,"Contents/Resources/ChromeExtension"),path.join(support,"ChromeExtension"));
    fs.symlinkSync(path.join(os.homedir(),"Library/Application Support/Patter/Models"),path.join(support,"Models"));
  } else {
    registration.path=path.join(scratch,"native-fixture");
    write(registration.path,`#!/usr/bin/env python3
import sys, struct, json, base64, array
r=sys.stdin.buffer
while True:
 h=r.read(4)
 if len(h)!=4: break
 n=struct.unpack("<I",h)[0]; m=json.loads(r.read(n)); out={"id":m["id"]}
 def mt(text):
  special={"Test wrapping.":"W"*240,"See {1} for more information.":"丢失占位符","Press {1} to inspect {2}.":"检查 {2} 时按 {1}。"}
  return special.get(text) or ("هذه مكتبة عامة." if m.get("target")=="Arabic" else "译:"+text)
 log=open(${JSON.stringify(path.join(scratch,"native-log"))},"a")
 if m["type"] in ("open","info"): out["engine"]={"model":"fixture","provider":"","host":"","exposure":"thisMac"}
 if m["type"]=="texts":
  out["translations"]=[mt(t) for t in m["texts"]]
  for t in m["texts"]: log.write(json.dumps(["text",m["tab"],None,t])+"\\n")
 if m["type"]=="audio":
  a=array.array("h",base64.b64decode(m["pcm16Base64"])); active=[x for x in a if abs(x)>50]
  crossings=sum((i<0)!=(j<0) for i,j in zip(active,active[1:]))
  out["text"]="voice A" if crossings<2400 else "voice B"
  out["translation"]="音频A" if crossings<2400 else "音频B"
 if m["type"]!="texts": log.write(json.dumps([m["type"],m["tab"],out.get("text"),m.get("text")])+"\\n")
 log.close()
 b=json.dumps(out).encode();sys.stdout.buffer.write(struct.pack("<I",len(b))+b);sys.stdout.buffer.flush()
`);
    fs.chmodSync(registration.path,0o755);
  }
  write(manifest,JSON.stringify(registration));
  const chromeRegistration={...registration};
  if (realApp) {
    // cfprefsd uses the login account even with a temporary CFFIXED_USER_HOME.
    // NSArgumentDomain applies these QA preferences only to this host process.
    const wrapper=path.join(scratch,"native-local-qa");
    const local=Buffer.from(JSON.stringify({devices:[],stages:{},overrides:{}})).toString("hex");
    write(wrapper,'#!/usr/bin/env python3\nimport os,sys\napp='+JSON.stringify(registration.path)
      +'\nos.execv(app,[app,*sys.argv[1:],"-saveTranscripts","YES","-inferenceEndpoints.v1","<'+local+'>","-excludedSources","()","-understoodLanguages","()","-chromeShortcuts.v1","{}"])\n');
    fs.chmodSync(wrapper,0o755);chromeRegistration.path=wrapper;
  }
  write(path.join(profile,"NativeMessagingHosts/app.patter.chrome.json"),JSON.stringify(chromeRegistration));
  // CFFIXED_USER_HOME isolates both Foundation preferences and Patter model registrations.
  const fixtureA=realApp ? path.join(scratch,"a.wav") : null, fixtureB=realApp ? path.join(scratch,"b.wav") : null;
  if(realApp) for(const [p,t] of [[fixtureA,"The library opens on Friday. We will meet at the library."],[fixtureB,"The train leaves at noon. I am waiting at the station."]]){
    const rc=spawnSync("say",["-v","Samantha","-r","150","-o",p,"--file-format=WAVE","--data-format=LEI16@16000",t]); if(rc.status)throw Error("say fixture failed");
  }
  const videoAudio=fixtureA || path.join(scratch,"video-audio.wav");
  if (!realApp) write(videoAudio,tone(400));
  const video=path.join(scratch,"media.webm");
  const encoded=spawnSync("ffmpeg",["-nostdin","-loglevel","error","-f","lavfi","-i","color=c=navy:s=360x240:r=10","-i",videoAudio,
    "-c:v","libvpx","-b:v","64k","-c:a","libopus","-shortest",video],{encoding:"utf8"});
  assert.equal(encoded.status,0,encoded.stderr || "ffmpeg with libvpx/libopus is required");
  server=http.createServer((req,res)=>{
    if(req.url.startsWith("/tone")) {res.setHeader("Content-Type","audio/wav");res.end(realApp ? fs.readFileSync(req.url==="/tone1" ? fixtureA : fixtureB) : tone(req.url==="/tone1" ? 400:900));return;}
    res.setHeader("Content-Type","text/html; charset=utf-8");
    if (req.url==="/media.webm") {res.setHeader("Content-Type","video/webm");res.end(fs.readFileSync(video));return;}
    if (req.url==="/reading") {res.end(fs.readFileSync(path.join(__dirname,"reading-page.html")));return;}
    if (req.url==="/captions.vtt") {res.setHeader("Content-Type","text/vtt");res.end("WEBVTT\n\n00:00.000 --> 00:30.000\nThe library opens on Friday.\n");return;}
    if (req.url==="/video") {res.end('<title>Video QA</title><button id=full onclick="document.querySelector(\'video\').requestFullscreen()">Fullscreen</button><video width=360 height=240 controls loop src=/media.webm><track id=site-cc kind=subtitles label=English srclang=en src=/captions.vtt></video>');return;}
    if (req.url==="/embed") {res.end('<audio loop controls src=/tone2></audio><p>fixture-secret-in-frame</p>');return;}
    const frame=req.url==="/iframe" ? '<iframe src="http://localhost:'+server.address().port+'/embed" allow=autoplay></iframe>' : "";
    res.end('<!doctype html><meta charset=utf-8><title>Local Patter fixture</title><p id=first>The library opens on Friday.</p><p id=link>We <a href="#next">meet</a> there.</p><p translate=no>fixture-secret-no</p><pre>fixture-secret-code</pre><form><p>fixture-secret-form</p><input type=password value=fixture-secret-password></form><div contenteditable=true><p>fixture-secret-edit</p></div>'+frame+'<audio controls loop src="/tone'+(req.url==="/b"?2:1)+'"></audio>');
  });await new Promise(r=>server.listen(0,"127.0.0.1",r));
  const url="http://127.0.0.1:"+server.address().port;
  context=await chromium.launchPersistentContext(profile,{executablePath:process.env.PATTER_CHROMIUM,channel:"chromium",headless:true,
    ignoreDefaultArgs:["--mute-audio","--disable-extensions"],
    env:{...process.env,HOME:scratch,CFFIXED_USER_HOME:scratch},
    args:["--enable-unsafe-extension-debugging","--autoplay-policy=no-user-gesture-required","--accept-lang=ja-JP,ja"]});
  const cdp=await context.browser().newBrowserCDPSession();
  const installed=await cdp.send("Extensions.loadUnpacked",{path:ext});
  assert.equal(installed.id,id);
  let worker=context.serviceWorkers()[0] || await context.waitForEvent("serviceworker"); assert.ok(worker.url().includes(id));
  const a=await context.newPage(), b=await context.newPage();
  await Promise.all([a.goto(url+"/a"),b.goto(url+"/b")]);
  async function popupFor(page) {
    const popupURL="chrome-extension://"+id+"/popup.html";
    const previous=(await cdp.send("Target.getTargets",{filter:[{}]})).targetInfos.filter(t=>t.url===popupURL);
    for(const old of previous) await cdp.send("Target.closeTarget",{targetId:old.targetId}).catch(()=>{});
    await page.bringToFront();
    const {targetInfos}=await cdp.send("Target.getTargets",{filter:[{type:"tab"}]});
    const targetInfo=targetInfos.find(t=>t.url===page.url()); assert.ok(targetInfo,JSON.stringify(targetInfos));
    await cdp.send("Extensions.triggerAction",{id,targetId:targetInfo.targetId});
    const popup=await poll(async()=>(await cdp.send("Target.getTargets",{filter:[{}]})).targetInfos.find(t=>t.url===popupURL && !previous.some(old=>old.targetId===t.targetId)),"action popup");
    const {sessionId}=await cdp.send("Target.attachToTarget",{targetId:popup.targetId,flatten:false});
    let counter=0;
    async function evaluate(expression) {
      const call=++counter;
      const response=new Promise((resolve,reject)=>{
        const timer=setTimeout(()=>{cdp.off("Target.receivedMessageFromTarget",listen);reject(Error("No popup reply"));},5000);
        function listen(row) {
          if(row.sessionId!==sessionId)return;
          const r=JSON.parse(row.message); if(r.id!==call)return;
          clearTimeout(timer);cdp.off("Target.receivedMessageFromTarget",listen);
          if(r.error||r.result?.exceptionDetails)reject(Error(JSON.stringify(r)));else resolve(r.result.result.value);
        }
        cdp.on("Target.receivedMessageFromTarget",listen);
      });
      await cdp.send("Target.sendMessageToTarget",{sessionId,message:JSON.stringify({id:call,method:"Runtime.evaluate",params:{expression,returnByValue:true,userGesture:true,awaitPromise:true}})});
      return response;
    }
    return {evaluate,locator(selector) {
      const node="document.querySelector("+JSON.stringify(selector)+")";
      return {
        click:async()=>{await poll(()=>evaluate(node+" && !"+node+".disabled"),"enabled "+selector);await evaluate(node+".click()");},
        selectOption:async value=>{await poll(()=>evaluate(node+" && !"+node+".disabled"),"enabled language");await evaluate(node+".value="+JSON.stringify(value)+";"+node+".dispatchEvent(new Event('change'))");},
        textContent:()=>evaluate(node+".textContent")
      };
    }};
  }
  let popup=await popupFor(a);
  // Chrome's accessibility tree includes text inside a closed shadow root.
  // Scope the check to the live caption role; the fixture also contains English paragraphs.
  async function checkCaption(page, own, other, translated) {
    const session=await context.newCDPSession(page);
    try {
      return await poll(async()=>{
        const {nodes}=await session.send("Accessibility.getFullAXTree");
        const status=nodes.find(n=>n.role?.value==="status");
        if (!status) return false;
        const children=new Map(nodes.map(n=>[n.nodeId,n]));
        const stack=[status], text=[];
        while(stack.length) {
          const n=stack.pop(); if (!n) continue;
          if(n.role?.value==="StaticText")text.push(n.name?.value || "");
          for(const key of n.childIds || []) stack.push(children.get(key));
        }
        const caption=text.join(" ");
        assert.ok(!other.test(caption),caption);
        if (own.test(caption) && translated.test(caption)) { console.log(caption); return true; }
        return false;
      },"real bilingual subtitle "+own,60000);
    } finally {await session.detach();}
  }
  await poll(()=>popup.evaluate("document.querySelector('#language')?.disabled===false"),"language picker initialized");
  const codes=await popup.evaluate("[...document.querySelector('#language').options].map(o=>o.lang)");
  const nativeCodes=JSON.parse(fs.readFileSync(path.resolve(__dirname,"../../apps/macos/Sources/Patter/Captions/CaptionStyle.swift"),"utf8").match(/static let codes = (\[[^\]]+\])/)[1]);
  assert.deepEqual(codes,nativeCodes);
  assert.ok(await popup.evaluate("(async()=>document.querySelector('#language').value===new Intl.DisplayNames('en',{type:'language'}).of(new Intl.Locale((await chrome.i18n.getAcceptLanguages())[0]).language))()"));
  // The menu that draws the picker: search, keyboard, and Escape leaves the choice alone.
  const press=key=>`document.querySelector('#language-search').dispatchEvent(new KeyboardEvent('keydown',{key:'${key}',bubbles:true,cancelable:true}))`;
  const search=text=>`(()=>{const s=document.querySelector('#language-search');s.value='${text}';s.dispatchEvent(new Event('input'));return [...document.querySelectorAll('#language-list li:not([hidden])')].map(r=>r.dataset.value).join();})()`;
  await popup.locator("#language-button").click();
  assert.equal(await popup.evaluate("document.activeElement.id"),"language-search");
  assert.equal(await popup.evaluate(search("francais")),"French","accents are optional");
  assert.equal(await popup.evaluate(search("chinese")),"Chinese,zh-Hans,zh-Hant");
  await popup.evaluate(press("ArrowDown")); await popup.evaluate(press("Enter"));
  assert.deepEqual(await popup.evaluate("[document.querySelector('#language').value,document.querySelector('#language-panel').hidden,document.activeElement.id]"),["zh-Hans",true,"language-button"]);
  await popup.locator("#language-button").click(); await popup.evaluate(search("korean")); await popup.evaluate(press("Escape"));
  assert.deepEqual(await popup.evaluate("[document.querySelector('#language').value,document.querySelector('#language-panel').hidden]"),["zh-Hans",true]);
  console.log("PASS: the language menu searches in any spelling, works from the keyboard and cancels cleanly.");
  await popup.locator("#language").selectOption("Chinese");
  await popup.locator("[data-mode=bilingual]").click();
  try { await a.locator("#first [data-patter-owned=translation]").waitFor({timeout:45000}); }
  catch(e) { throw Error(e.message+"; popup status="+await popup.locator("#status").textContent()); }
  assert.equal(await b.locator("[data-patter-owned]").count(),0);
  assert.equal(await a.locator("[translate=no] [data-patter-owned]").count(),0);
  assert.equal(await a.locator("form [data-patter-owned],[contenteditable] [data-patter-owned],pre [data-patter-owned]").count(),0);
  assert.equal(await a.locator("input[type=password]").inputValue(),"fixture-secret-password");
  await a.evaluate(()=>{let p=document.createElement("p");p.id="new";p.textContent="The train leaves at noon.";document.body.prepend(p);});
  await a.locator("#new [data-patter-owned]").waitFor({timeout:30000});
  await popup.locator("[data-mode=replace]").click();
  await poll(async()=>!(await a.locator("#first").innerText()).includes("The library") || (await a.locator("#first").innerText()).startsWith("译:"),"text replacement");
  assert.equal(await a.locator("#link a").getAttribute("href"),"#next");
  await a.locator("#link [data-patter-owned=translation]").waitFor({timeout:30000});
  assert.equal(await a.locator("#link a").innerText(),"meet");
  await a.evaluate(()=>document.querySelector("#first").firstChild.data="The website changed this text.");
  await popup.locator("[data-mode=original]").click();
  await poll(async()=>await a.locator("#first").innerText()==="The website changed this text.","restore latest owned text");
  assert.equal(await a.locator("#link").innerText(),"We meet there.");
  if (realApp) {
    for (const [choice, original, expected] of [
      ["zh-Hant", "图书馆准备开门，读者可以借书。", "圖書館準備開門，讀者可以借書。"],
      ["zh-Hans", "圖書館準備開門，讀者可以借書。", "图书馆准备开门，读者可以借书。"]
    ]) {
      await a.evaluate(text => { document.querySelector("#first").textContent = text; }, original);
      await popup.locator("#language").selectOption(choice);
      await popup.locator("[data-mode=bilingual]").click();
      await poll(async () => await a.locator("#first [data-patter-owned=translation]").textContent({timeout:500}).catch(()=>"") === expected,
        "Chinese script projection " + choice, 30000);
      await popup.locator("[data-mode=original]").click();
      await poll(async () => await a.locator("#first").innerText() === original, "restore source writing system");
      console.log(choice, original, expected);
    }
    await popup.locator("#language").selectOption("Chinese");
  }
  // Both tabs play at once; only the tab chosen in the action may reach the host.
  await b.evaluate(()=>document.querySelector("audio").play()); await a.evaluate(()=>document.querySelector("audio").play());
  await popup.locator("#capture").click();
  await poll(async()=>await a.locator("[data-patter-owned=captions]").count(),"tab A overlay");
  if (!realApp) {
    await poll(()=>{try{return fs.readFileSync(path.join(scratch,"native-log"),"utf8").includes('"voice A"')}catch{return false}},"tab A PCM");
    const log=fs.readFileSync(path.join(scratch,"native-log"),"utf8");
    assert.ok(!log.includes('"voice B"'),log);
  } else {
    await checkCaption(a,/library/i,/train leaves|at the station/i,/图书馆|圖書館/);
    if (sharedProbe) {
      const processes=()=>spawnSync("/bin/ps",["-axo","pid=,ppid=,command="],{encoding:"utf8"}).stdout.trim().split("\n")
        .map(line=>line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/)).filter(Boolean);
      const workerName=path.join(path.basename(path.dirname(realApp)),path.basename(realApp),"Contents/Helpers/patter-mlx-worker")+" ";
      const workers=()=>processes().filter(p=>p[3].includes(workerName) && p[3].includes(path.basename(scratch)));
      activeWorkers=workers;
      const initial=await poll(()=>workers()[0],"Chrome MLX worker");
      servicePID=Number(initial[2]); const workerPID=Number(initial[1]);
      assert.ok(processes().some(p=>Number(p[1])===servicePID && p[3].endsWith(" --local-inference-service")));
      const files=spawnSync("/usr/sbin/lsof",["-n","-a","-p",String(servicePID),"-U","-Fn"],{encoding:"utf8"}).stdout;
      const socketPath=files.match(/^n(\/private\/tmp\/patter-[^\n]+\/inference\.sock)$/m)?.[1];
      assert.ok(socketPath,"private service socket");
      assert.equal(fs.lstatSync(path.dirname(socketPath)).mode & 0o777,0o700);
      assert.equal(fs.lstatSync(socketPath).mode & 0o777,0o600);
      // This Node process has the same UID but a different code signature.
      // The service should return only a denial before reading a request.
      const denied=await new Promise((resolve,reject)=>{
        const socket=require("node:net").connect(socketPath);
        const chunks=[];
        socket.on("data",c=>chunks.push(c));socket.once("close",()=>resolve(Buffer.concat(chunks)));
        socket.once("error",reject);socket.setTimeout(5000,()=>{socket.destroy();reject(Error("Peer authentication did not close"));});
      });
      const rejected=JSON.parse(denied.subarray(4).toString());
      assert.ok(rejected.error && !rejected.text && !rejected.translation);
      console.log("PASS: local socket uses owner-only modes and rejects a same-UID client with a different code signature.");
      const audioFile=path.join(scratch,"Patter-Desktop-QA.wav");
      fs.copyFileSync(fixtureB,audioFile);
      const run=spawnSync("/usr/bin/swift",[path.join(__dirname,"open-audio.swift"),realApp,audioFile,scratch],{encoding:"utf8",timeout:20000});
      assert.equal(run.status,0,run.stderr);desktopPID=Number(run.stdout.trim());
      assert.ok(Number.isInteger(desktopPID) && desktopPID>1);
      const database=path.join(prefs,"Patter/History/transcripts.sqlite");
      const sql="SELECT original || '|' || translation FROM lines WHERE name='Patter-Desktop-QA' AND translation IS NOT NULL";
      await poll(()=>{
        assert.deepEqual(workers().map(p=>Number(p[1])),[workerPID],"desktop + Chrome should retain one compatible worker");
        const q=spawnSync("/usr/bin/sqlite3",[database,sql],{encoding:"utf8"});
        return q.status===0 && /train|station/i.test(q.stdout) && /火车|车站|列车|火車|車站|列車/.test(q.stdout);
      },"desktop file translated by the same running worker",60000);
      console.log("PASS: desktop document-open and Chrome tab completed bilingual captions with one shared MLX worker (service "+servicePID+", worker "+workerPID+").");
      await a.locator("audio").evaluate(audio=>audio.pause());
      const quietAt=Date.now();
      await poll(()=>workers().length===0,"idle source releases warm weights during silence",45000);
      const quietMS=Date.now()-quietAt;
      assert.ok(quietMS>=20000,"the quiet session should retain its warm worker briefly");
      assert.ok(await worker.evaluate(async()=>(await chrome.tabCapture.getCapturedTabs()).some(t=>t.status==="active")));
      await a.locator("audio").evaluate(audio=>audio.play());
      await poll(()=>workers().length===1,"resume after silent interval",20000);
      console.log("PASS: weights unloaded after "+quietMS+" ms of silence while the tab remained enrolled; playback resumed.");
    }
  }
  popup=await popupFor(b);
  await poll(()=>popup.evaluate("document.querySelector('#language')?.value==='Chinese'"),"saved target reused");
  await popup.locator("#capture").click();
  await poll(async()=>await b.locator("[data-patter-owned=captions]").count(),"tab B overlay");
  if (!realApp) {
    await poll(()=>fs.readFileSync(path.join(scratch,"native-log"),"utf8").includes('"voice B"'),"tab B PCM");
    const messages=fs.readFileSync(path.join(scratch,"native-log"),"utf8").trim().split("\n").map(JSON.parse);
    const audio=messages.filter(m=>m[0]==="audio");
    const first=audio[0][1];
    assert.ok(audio.filter(m=>m[1]===first).every(m=>m[2]==="voice A"));
    assert.ok(audio.filter(m=>m[1]!==first).every(m=>m[2]==="voice B"));
  } else {
    await checkCaption(b,/train|station/i,/library/i,/火车|车站|列车|火車|車站|列車/);
  }
  await popup.locator("#capture").click();
  await poll(()=>worker.evaluate(async()=>(await chrome.tabCapture.getCapturedTabs()).filter(t=>t.status==="active").length===1),"stopping B preserves A");
  if (sharedProbe) {
    const db=path.join(prefs,"Patter/History/transcripts.sqlite");
    const count=()=>Number(spawnSync("/usr/bin/sqlite3",[db,"SELECT count(*) FROM lines WHERE name LIKE 'Chrome%' AND lower(original) LIKE '%library%'"],{encoding:"utf8"}).stdout.trim());
    const pending=count();
    await poll(()=>count()>pending && activeWorkers().length===1,"the other source continues after explicit single-tab stop",15000);
    popup=await popupFor(a);
    const starting=Date.now();
    await popup.locator("#capture").click();
    await poll(()=>activeWorkers().length===0,"explicit last source stop releases MLX weights",9500);
    const elapsed=Date.now()-starting; assert.ok(elapsed<10000);
    console.log("PASS: the remaining source continued after one stopped; explicitly stopping the last released the worker in "+elapsed+" ms.");
    await popup.locator("#capture").click();
    await poll(()=>activeWorkers().length===1,"capture restarts after explicit stop",20000);
  }
  await a.goto(url+"/next");
  await poll(()=>worker.evaluate(async()=>{const info=await chrome.tabCapture.getCapturedTabs();return info.every(i=>["stopped","error"].includes(i.status));}),"navigation stops tracks");
  if (realApp) {
    popup=await popupFor(a);
    await popup.locator("[data-mode=bilingual]").click();
    try { await a.locator("#first [data-patter-owned=translation]").waitFor({timeout:45000}); }
    catch (e) { throw Error(e.message+"; status="+await popup.locator("#status").textContent()); }
    await popup.locator("#capture").click();
    await poll(async()=>await a.locator("[data-patter-owned=captions]").count(),"capture before revocation");
    fs.unlinkSync(manifest);
    await poll(async()=>(await a.locator("[data-patter-owned]").count())===0,"revocation removes translations and captions");
    await poll(()=>worker.evaluate(async()=>(await chrome.tabCapture.getCapturedTabs()).every(i=>["stopped","error"].includes(i.status))),"revocation stops capture");
    console.log("PASS: revoking the temporary host registration restores the page and stops tab audio.");
    const db=path.join(prefs,"Patter/History/transcripts.sqlite");
    const sql="SELECT COALESCE(group_concat(original,' '),'') || '|' || COALESCE(group_concat(translation,' '),'') FROM lines GROUP BY session,source ORDER BY MIN(start)";
    const result=spawnSync("/usr/bin/sqlite3",[db,sql],{encoding:"utf8"});
    assert.equal(result.status,0,result.stderr);
    const tracks=result.stdout.trim().split("\n");
    assert.ok(tracks.some(t=>/library/i.test(t) && /图书馆|圖書館/.test(t) && !/station/i.test(t)),result.stdout);
    assert.ok(tracks.some(t=>/train|station/i.test(t) && /火车|车站|列车|火車|車站|列車/.test(t) && !/library/i.test(t)),result.stdout);
    console.log("PASS: opt-in SQLite history retains distinct bilingual Chrome sources.");
    write(manifest,JSON.stringify(registration));
  }
  if (evidence) fs.mkdirSync(evidence,{recursive:true});
  await a.goto(url+"/reading");
  await checkReading(a,popupFor,evidence,realApp,()=>fs.readFileSync(path.join(scratch,"native-log"),"utf8").trim().split("\n")
    .map(line=>JSON.parse(line)).filter(row=>row[0]==="text").map(row=>row[3]));
  await Promise.all([a.goto(url+"/video"),b.goto(url+"/iframe")]);
  const embed=await poll(()=>b.frames().find(f=>f.url().startsWith("http://localhost:")),"cross-origin subframe");
  await embed.locator("audio").evaluate(audio=>audio.play());
  popup=await popupFor(b);
  await popup.locator("#capture").click();
  await popup.locator("[data-mode=replace]").click();
  await poll(async()=>await b.locator("#first").innerText()!=="The library opens on Friday.","active replacement before uninstall");
  const fixed=await b.locator("[data-patter-owned=captions]").evaluate(node=>[
    node.parentNode===document.documentElement,node.style.left,node.style.bottom,window.innerWidth]);
  assert.deepEqual(fixed,[true,fixed[3]/2+"px","24px",fixed[3]]);
  await checkCaption(b,realApp ? /train|station/i : /voice B/i,/library|voice A/i,realApp ? /火车|车站|列车|火車|車站|列車/ : /音频B/);
  if (evidence) { fs.mkdirSync(evidence,{recursive:true}); await b.screenshot({path:path.join(evidence,"chrome-iframe.png")}); }
  assert.equal(await embed.locator("[data-patter-owned]").count(),0);
  assert.equal(await embed.locator("p").textContent(),"fixture-secret-in-frame");
  assert.equal(await b.locator("form p").innerText(),"fixture-secret-form");
  assert.equal(await b.locator("[contenteditable] p").innerText(),"fixture-secret-edit");
  if (!realApp) assert.ok(!fs.readFileSync(path.join(scratch,"native-log"),"utf8").includes("fixture-secret"));
  await popup.locator("#show-captions").click();
  await b.locator("[data-patter-owned=captions]").waitFor({state:"hidden"});
  popup=await popupFor(b);
  await poll(()=>popup.evaluate("document.querySelector('#caption-display')?.hidden===false && document.querySelector('#show-captions')?.checked===false"),"manual display preference survives reopening popup");
  assert.ok(await worker.evaluate(async()=>(await chrome.tabCapture.getCapturedTabs()).some(t=>t.status==="active")));
  await popup.locator("#show-captions").click();
  await b.locator("[data-patter-owned=captions]").waitFor();
  console.log("PASS: manually hiding captions for an embedded player keeps its tab capture running and can be reversed from the popup.");
  await a.locator("video").evaluate(video=>video.play());
  const siteCC=a.locator("#site-cc");
  await siteCC.evaluate(el=>el.track.mode="showing");
  await a.waitForFunction(()=>document.querySelector("#site-cc").track.activeCues.length>0);
  popup=await popupFor(a);
  await popup.locator("#capture").click();
  await poll(()=>popup.evaluate("!document.querySelector('#player-captions').hidden"),"player CC explanation at startup");
  const overlay=a.locator("[data-patter-owned=captions]");
  assert.ok(!await overlay.isVisible());
  assert.equal(await siteCC.evaluate(el=>el.track.mode),"showing");
  await a.locator("video").evaluate(video=>video.pause());
  assert.ok(!await overlay.isVisible());
  await a.evaluate(()=>{ document.body.style.minHeight="220vh"; window.scrollTo(0,innerHeight); });
  await overlay.waitFor();
  await a.evaluate(()=>window.scrollTo(0,0));
  await overlay.waitFor({state:"hidden"});
  await a.locator("video").evaluate(video=>video.play());
  await siteCC.evaluate(el=>el.track.mode="hidden");
  await overlay.waitFor();
  await poll(()=>popup.evaluate("document.querySelector('#player-captions').hidden"),"Patter resumes for a hidden track");
  await a.addStyleTag({content:"body div, [data-patter-owned=captions] { display:block !important; }"});
  await a.locator("video").evaluate(video=>{
    const track=document.createElement("track");
    track.id="extra-cc"; track.kind="captions"; track.label="Patter"; track.src="/captions.vtt";
    video.append(track); track.track.mode="showing";
  });
  await overlay.waitFor({state:"hidden"});
  await a.locator("#extra-cc").evaluate(el=>el.remove());
  await overlay.waitFor();
  await a.locator("video").evaluate(video=>video.addTextTrack("metadata","Chapters").mode="showing");
  await checkCaption(a,realApp ? /library/i : /voice A/i,/station|voice B/i,realApp ? /图书馆|圖書館/ : /音频A/);
  await a.locator("#full").click();
  await poll(()=>a.evaluate(()=>document.fullscreenElement===document.querySelector("video")),"HTML video enters fullscreen");
  await poll(()=>a.evaluate(real=>{
    const track=[...document.querySelector("video").textTracks].find(t=>t.label==="Patter");
    const text=track?.activeCues?.[0]?.text || "";
    return track?.mode==="showing" && (real ? /library|图书馆|圖書館/i : /voice A/i).test(text);
  },!!realApp),"fullscreen video caption cue",60000);
  if (evidence) await a.screenshot({path:path.join(evidence,"chrome-fullscreen.png")});
  await siteCC.evaluate(el=>el.track.mode="showing");
  const ownMode=()=>a.locator("video").evaluate(video=>[...video.textTracks].find(t=>t.label==="Patter")?.mode);
  await poll(async()=>await ownMode()==="disabled","Patter yields in fullscreen");
  assert.equal(await siteCC.evaluate(el=>el.track.mode),"showing");
  assert.ok(!await overlay.isVisible());
  if (evidence) await a.screenshot({path:path.join(evidence,"chrome-player-cc.png")});
  await siteCC.evaluate(el=>el.track.mode="disabled");
  await poll(async()=>await ownMode()==="showing","Patter resumes in fullscreen");
  await siteCC.evaluate(el=>el.track.mode="showing");
  await poll(async()=>await ownMode()==="disabled","site track selected before uninstall");
  console.log("PASS: existing player subtitles take precedence inline and fullscreen, hidden tracks and metadata do not suppress Patter, toggling CC restores the translation.");
  console.log("PASS: fullscreen video shows a native text-track cue while the other tab captions its cross-origin player at the viewport edge.");
  const uninstallAt=Date.now();
  await cdp.send("Extensions.uninstall",{id});
  await poll(async()=>!(await cdp.send("Extensions.getExtensions")).extensions.some(x=>x.id===id),"extension removed from temporary browser");
  await poll(async()=>!(await a.locator("[data-patter-owned]").count()) && !(await b.locator("[data-patter-owned]").count()),"uninstall cleans both pages");
  await poll(async()=>await b.locator("#first").innerText()==="The library opens on Friday.","uninstall restores original text");
  assert.equal(await a.locator("video").evaluate(video=>[...video.textTracks].find(t=>t.label==="Patter")?.mode),"disabled");
  assert.equal(await siteCC.evaluate(el=>el.track.mode),"showing");
  await poll(async()=>!(await cdp.send("Target.getTargets",{filter:[{}]})).targetInfos.some(t=>t.url.startsWith("chrome-extension://"+id+"/")),"uninstall tears down extension contexts");
  if (realApp) {
    const support=path.join(prefs,"Patter");
    const locks=[".chrome-audio.lock",".chrome-session.lock"].map(name=>path.join(support,name));
    assert.ok(locks.every(file=>fs.existsSync(file)));
    await poll(()=>spawnSync("/usr/bin/python3",["-c","import fcntl,sys; files=[open(p,'rb') for p in sys.argv[1:]]; [fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB) for f in files]",...locks]).status===0,"uninstall releases native host and capture leases");
  }
  const before=await embed.locator("audio").evaluate(audio=>audio.currentTime);
  await poll(()=>embed.locator("audio").evaluate((audio,before)=>!audio.paused && Math.abs(audio.currentTime-before)>.1,before),"media playback continues after uninstall");
  console.log("PASS: uninstall restores edited text, removes native full-screen cues and page overlays, destroys extension contexts and leaves media playing.");
  if (sharedProbe) {
    await poll(()=>activeWorkers().length===0,"unexpected client disconnect releases the last weights",10000);
    const elapsed=Date.now()-uninstallAt; assert.ok(elapsed<10000,"model release must follow client disconnect promptly");
    console.log("PASS: after uninstall the last model worker was gone in "+elapsed+" ms.");
    await poll(()=>{try{process.kill(servicePID,0);return false;}catch(e){return e.code==="ESRCH";}},"shared service exits after last work",45000);
    console.log("PASS: the per-user inference service exits after 30 seconds without work.");
  }
  console.log("PASS: extension action, reversible DOM and latest site edits, dynamic text, exclusions, two simultaneous same-origin tab sources, single-tab stop and navigation cleanup ("+(realApp?"MLX":"native fixture")+").");
})().catch(e=>{console.error(e);process.exitCode=1}).finally(async()=>{
  if (desktopPID) { try {process.kill(desktopPID,"SIGTERM");} catch {} }
  await context?.close();server?.close();fs.rmSync(scratch,{recursive:true,force:true});
});
