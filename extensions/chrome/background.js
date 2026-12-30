import {chosenTarget, codeFor, titleFor} from "./languages.js";
const sessions = new Map();
const operations = new Map();
const pending = new Map();
const notices = new Map();
const page = name => chrome.runtime.getURL(name);
const translate = key => chrome.i18n.getMessage(key);
let host, audioController, offscreenTransition=Promise.resolve(), syncedShortcuts="";

async function currentShortcuts() {
  try {
    const items = await chrome.commands.getAll(), out = {};
    for (const c of items) {
      if (c.name === "translate-page" || c.name === "translate-selection" || c.name === "rewrite-selection") {
        out[c.name] = c.shortcut || "";
      }
    }
    return out;
  } catch { return undefined; }
}
function noteShortcuts(shortcuts) {
  if (shortcuts) syncedShortcuts = JSON.stringify(shortcuts);
  return shortcuts;
}
async function syncShortcutsIfChanged(tab) {
  if (!host || !Number.isInteger(tab)) return;
  const shortcuts = await currentShortcuts();
  if (!shortcuts) return;
  const encoded = JSON.stringify(shortcuts);
  if (encoded === syncedShortcuts || !host) return;
  syncedShortcuts = encoded;
  await native("info",{tab,key:crypto.randomUUID()},{shortcuts}).catch(()=>{});
}

function remember(tab, message) {
  notices.set(tab, message);
  if (notices.size > 64) notices.delete(notices.keys().next().value);
}
function alive(s) { return sessions.get(s.tab) === s; }
function view(tab) {
  const s = sessions.get(tab);
  return {mode:s?.mode || "original", reading:s?.reading, engine:s?.engine, audio:!!s?.audio, displayCaptions:s?.displayCaptions !== false,
    playerCaptions:!!(s?.audio && s.playerCaptions), target:s?.target, notice:notices.get(tab)};
}
function native(type, s, fields = {}) {
  if (!host) {
    const port = chrome.runtime.connectNative("app.patter.chrome");
    host = port;
    port.onMessage.addListener(row => {
      if (row.event === "revoked") { port.disconnect(); disconnected(); return; }
      if (row.event === "original" || row.event === "notice") {
        const s = sessions.get(row.tab);
        if (s?.key !== row.session || !s.audio) return;
        if (row.event === "notice") remember(s.tab,row.message);
        else if (pending.has(row.id)) void content(s,{action:"line",text:row.text,translation:""}).catch(()=>{});
        return;
      }
      const call = pending.get(row.id);
      if (!call) return;
      pending.delete(row.id); clearTimeout(call.timer);
      if (row.error) call.reject(new Error(row.error)); else call.resolve(row);
    });
    function disconnected() {
      if (host !== port) return;
      host = null;
      syncedShortcuts = "";
      for (const call of pending.values()) { clearTimeout(call.timer); call.reject(new Error(translate("setup"))); }
      pending.clear();
      for (const s of [...sessions.values()]) { remember(s.tab, translate("disconnected")); closeSession(s); }
    }
    port.onDisconnect.addListener(() => { void chrome.runtime.lastError; disconnected(); });
  }
  if (pending.size >= 48) return Promise.reject(new Error(translate("overflow")));
  const id = crypto.randomUUID();
  return new Promise((resolve,reject) => {
    const timer = setTimeout(() => { pending.delete(id); reject(new Error(translate("disconnected"))); }, 120000);
    pending.set(id, {timer,resolve,reject});
    try { host.postMessage({id,type,tab:s.tab,session:s.key,target:s.target,...fields}); }
    catch (e) { pending.delete(id); clearTimeout(timer); reject(e); }
  });
}
function content(s, message) {
  return chrome.tabs.sendMessage(s.tab, {to:"content",session:s.key,...message}, {documentId:s.document});
}
function offscreen(action,s, options = {}) {
  return chrome.runtime.sendMessage({to:"offscreen",action,tab:s.tab,session:s.key,...options});
}
let quiet;
/** Keeps the connection for a moment after the last request, so the next selection starts at once. */
function releaseHost(delay = 0) {
  clearTimeout(quiet);
  quiet = setTimeout(()=>{ if (!sessions.size && !pending.size && host) { const old = host; host = null; old.disconnect(); } },delay);
}
async function closeSession(s) {
  if (!alive(s)) return;
  sessions.delete(s.tab);
  s.audio = false; s.queue = [];
  if (s.document) void content(s,{action:"close"}).catch(()=>{});
  await offscreen("stop",s).catch(()=>{});
  void releaseOffscreen();
  if (host) {
    try { await native("close",s); } catch {}
    releaseHost(45000);
  }
  if (!sessions.has(s.tab)) void chrome.action.setBadgeText({tabId:s.tab,text:""}).catch(()=>{});
}
async function session(tab,target,language,automatic=false) {
  const existing = sessions.get(tab);
  if (existing) return existing;
  const [location, shortcuts] = await Promise.all([chrome.tabs.get(tab), currentShortcuts()]);
  if ((!location.active && !automatic) || location.incognito || !/^https?:\/\//i.test(location.url || "")) throw new Error(translate("unavailable"));
  if (sessions.size >= 40) {
    // Many tabs translated by rule. The oldest one that is only text returns to its original.
    const oldest = [...sessions.values()].find(s=>!s.audio && !s.preparingAudio);
    if (oldest) await closeSession(oldest);
  }
  const raced = sessions.get(tab);
  if (raced) return raced;
  const s = {tab,key:crypto.randomUUID(),target,language,mode:"original",audio:false,queue:[],document:null};
  sessions.set(tab,s); notices.delete(tab);
  try {
    const title=(location.title || "").trim();
    const opened = await native("open",s,{name:/^https?:/i.test(title) ? "" : title.slice(0,100),shortcuts:noteShortcuts(shortcuts)});
    if (!alive(s)) throw new Error(translate("changed"));
    s.engine = opened.engine;
    const {look} = await chrome.storage.local.get("look");
    const reading = {language,look,known:(opened.understood || []).map(codeFor).filter(Boolean),
      limits:opened.items ? {items:opened.items,characters:opened.characters,parallel:opened.parallel} : undefined};
    const [result] = await chrome.scripting.executeScript({target:{tabId:tab},files:["language.js","reader.js","content.js"]});
    s.document = result.documentId;
    if (!alive(s)) throw new Error(translate("changed"));
    await content(s,{action:"bind",reading});
    return s;
  } catch (e) { await closeSession(s); throw e; }
}
function ensureOffscreen() {
  offscreenTransition = offscreenTransition.catch(()=>{}).then(async() => {
    const ctx = await chrome.runtime.getContexts({contextTypes:["OFFSCREEN_DOCUMENT"],documentUrls:[page("offscreen.html")]});
    if (!ctx.length) await chrome.offscreen.createDocument({url:"offscreen.html",reasons:["USER_MEDIA"],justification:"Play and transcribe the tab audio selected by the user."});
  });
  return offscreenTransition;
}
function releaseOffscreen() {
  offscreenTransition = offscreenTransition.catch(()=>{}).then(async()=>{
    if ([...sessions.values()].some(s=>s.audio || s.preparingAudio)) return;
    const docs=await chrome.runtime.getContexts({contextTypes:["OFFSCREEN_DOCUMENT"],documentUrls:[page("offscreen.html")]});
    if (docs.length && ![...sessions.values()].some(s=>s.audio || s.preparingAudio)) await chrome.offscreen.closeDocument();
  }).catch(()=>{});
  return offscreenTransition;
}
function badge(s) {
  const text = s.audio ? "CC" : s.mode === "original" ? "" : s.reading?.pending ? "…" : "文";
  if (s.badge === text) return;
  s.badge = text;
  void chrome.action.setBadgeText({tabId:s.tab,text}).catch(()=>{});
}
function destination(engine) {
  if (!engine) return "";
  return engine.exposure === "thisMac" ? translate("onThisMac") : engine.exposure === "network"
    ? chrome.i18n.getMessage("onDevice",[engine.provider]) : chrome.i18n.getMessage("sentTo",[engine.host]);
}
/** The language of a page we may read, without translating anything. */
async function inspect(tab) {
  await chrome.scripting.executeScript({target:{tabId:tab},files:["language.js"]});
  const [{result}] = await chrome.scripting.executeScript({target:{tabId:tab},func:async()=>{
    let sample = "";
    for (const node of document.querySelectorAll("p,h1,h2,h3,li,blockquote,td,article,[lang]")) {
      if (node.closest("nav,header,footer,script,style,[data-patter-owned]")) continue;
      sample += node.textContent.slice(0,600) + "\n";
      if (sample.length > 4000) break;
    }
    if (sample.length < 200) sample += (document.body?.innerText || "").slice(0,4000);
    return globalThis.patterLanguage.page(sample,document.documentElement.lang);
  }});
  return result || null;
}

// ---- pages translated by rule ----
const declined = new Set();
const everywhere = {origins:["http://*/*","https://*/*"]};
const family = code => code?.split("-")[0];
const ruleKey = code => code === "zh-Hans" || code === "zh-Hant" ? code : family(code);
const sameTarget = (found, language, target) => family(found) === family(language) &&
  (family(found) !== "zh" || target === "Chinese" || found === "zh" || found === target);
async function consider(tab) {
  const {always=[],never=[],mode="bilingual"} = await chrome.storage.local.get(["always","never","mode"]);
  if (!always.length || sessions.has(tab) || declined.has(tab) || !await chrome.permissions.contains(everywhere)) return;
  const location = await chrome.tabs.get(tab);
  if (!location.active || location.incognito || location.status !== "complete" || !/^https?:/i.test(location.url || "")) return;
  if (never.includes(new URL(location.url).hostname)) return;
  const {target,language} = await chosenTarget(), found = await inspect(tab);
  if (!found || (!always.includes(ruleKey(found)) && !always.includes(family(found))) || sameTarget(found, language, target)) return;
  await enqueue(tab,async()=>{
    if (sessions.has(tab) || declined.has(tab)) return;
    await session(tab,target,language,true);
    return runPopup({action:"setMode",tab,mode,target,language});
  });
}
const attempt = tab => void consider(tab).catch(()=>{});

// ---- selections, from the menu or the keyboard ----
// A PDF viewer or restricted page may offer selected text to Chrome but reject scripts.
// Hand the selection to our own window once. Keep it out of URLs and persistent storage.
const detachedSelections = new Map();
// A cross-origin image may be visible but unreadable via canvas. Only a click on
// the separate capture button requests this crop. The tab never receives a full frame.
async function visibleImage(sender,rect) {
  const {tab,frameId} = sender;
  if (!tab?.active || tab.incognito || frameId !== 0 || !/^https?:/.test(sender.url) ||
      !tab.url || new URL(tab.url).origin !== new URL(sender.url).origin ||
      !rect || ![rect.left,rect.top,rect.right,rect.bottom].every(Number.isFinite) ||
      rect.left < 0 || rect.top < 0 || rect.right > 1 || rect.bottom > 1 ||
      rect.left >= rect.right || rect.top >= rect.bottom) return;
  const active = async()=>{
    const [current] = await chrome.tabs.query({active:true,windowId:tab.windowId});
    // sender.url may still be the original URL after history.pushState().
    return current?.id === tab.id && current.url === tab.url && !current.pendingUrl;
  };
  if (!await active()) return;
  const frame = await chrome.tabs.captureVisibleTab(tab.windowId,{format:"png"});
  if (!await active()) return;
  const bitmap = await createImageBitmap(await (await fetch(frame)).blob());
  try {
    const x = Math.ceil(rect.left * bitmap.width), y = Math.ceil(rect.top * bitmap.height);
    const w = Math.floor(rect.right * bitmap.width) - x, h = Math.floor(rect.bottom * bitmap.height) - y;
    if (w < 2 || h < 2) return;
    const scale = Math.min(1,2560 / Math.max(w,h));
    const canvas = new OffscreenCanvas(Math.max(1,Math.round(w*scale)),Math.max(1,Math.round(h*scale)));
    canvas.getContext("2d").drawImage(bitmap,x,y,w,h,0,0,canvas.width,canvas.height);
    const blob = await canvas.convertToBlob();
    return await new Promise((resolve,reject)=>{
      const reader = new FileReader();
      reader.onload = ()=>resolve(reader.result);
      reader.onerror = ()=>reject(reader.error);
      reader.readAsDataURL(blob);
    });
  } finally { bitmap.close(); }
}

async function showDetached(fallback) {
  const id = crypto.randomUUID();
  detachedSelections.set(id,fallback);
  setTimeout(()=>detachedSelections.delete(id),15000);
  await chrome.windows.create({type:"popup",width:480,height:350,url:page("selection.html") + "#" + id});
}
async function translateSelection(tab,{frame,rewrite=false,fallback="",imageURL,editable=false}={}) {
  const show = (target,options) => chrome.scripting.executeScript({target,args:[options],
    func:options=>void globalThis.patterSelection.translate(options)});
  if (frame === undefined) {
    // A shortcut does not say which frame holds the selection.
    await chrome.scripting.executeScript({target:{tabId:tab,allFrames:true},files:["selection.js"]});
    const found = await chrome.scripting.executeScript({target:{tabId:tab,allFrames:true},
      func:()=>({holds:globalThis.patterSelection.holds(),focused:document.hasFocus()})});
    const best = found.find(f=>f.result?.holds && f.result.focused && f.frameId) || found.find(f=>f.result?.holds) || found.find(f=>!f.frameId);
    return show({tabId:tab,frameIds:[best?.frameId ?? 0]},{rewrite});
  }
  try {
    await chrome.scripting.executeScript({target:{tabId:tab,frameIds:[frame]},files:["selection.js"]});
    return await show({tabId:tab,frameIds:[frame]},{rewrite,fallback,imageURL});
  } catch (e) {
    if (editable || rewrite || !fallback) throw e;
    if (frame) {
      try {
        await chrome.scripting.executeScript({target:{tabId:tab},files:["selection.js"]});
        return await show({tabId:tab},{fallback,fallbackOnly:true});
      } catch {}
    }
    return showDetached(fallback);
  }
}
async function togglePage(tab) {
  const s = sessions.get(tab), {mode="bilingual"} = await chrome.storage.local.get("mode");
  const next = s && s.mode !== "original" ? "original" : mode;
  return runPopup({action:"setMode",tab,mode:next,...await chosenTarget()});
}
async function perform(tab,action,details) {
  if (!tab?.id || tab.incognito) return;
  try {
    if (action === "page") await enqueue(tab.id,()=>togglePage(tab.id));
    else await translateSelection(tab.id,{...details,rewrite:action === "rewrite"});
  } catch (e) {
    remember(tab.id,e.message);
    void chrome.action.setBadgeText({tabId:tab.id,text:"!"}).catch(()=>{});
  }
}
chrome.runtime.onInstalled.addListener(()=>{
  chrome.contextMenus.removeAll(()=>{
    const documentUrlPatterns = ["http://*/*","https://*/*"];
    chrome.contextMenus.create({id:"selection",title:translate("menuSelection"),contexts:["selection"]});
    chrome.contextMenus.create({id:"image",title:translate("menuImage"),contexts:["image"],documentUrlPatterns});
    chrome.contextMenus.create({id:"rewrite",title:translate("menuRewrite"),contexts:["editable"],documentUrlPatterns});
    chrome.contextMenus.create({id:"page",title:translate("menuPage"),contexts:["page"],documentUrlPatterns});
  });
});
chrome.contextMenus.onClicked.addListener((info,tab)=>void perform(tab,info.menuItemId,{
  frame:info.frameId ?? 0, fallback:info.selectionText || "", editable:info.editable,
  imageURL:info.menuItemId === "image" ? info.srcUrl : undefined
}));
chrome.commands.onCommand.addListener((command,tab)=>{
  if (host && tab?.id) void syncShortcutsIfChanged(tab.id);
  void perform(tab,{"translate-page":"page","translate-selection":"selection","rewrite-selection":"rewrite"}[command]);
});

function enqueue(tab,work) {
  const job = (operations.get(tab) || Promise.resolve()).catch(()=>{}).then(work);
  operations.set(tab,job);
  const done = ()=>{ if (operations.get(tab)===job) operations.delete(tab); };
  job.then(done,done);
  return job;
}
async function runPopup(m) {
  const {action,tab} = m;
  if (action === "status") {
    if (host) void syncShortcutsIfChanged(tab);
    return view(tab);
  }
  if (action === "engine") {
    const shortcuts = noteShortcuts(await currentShortcuts());
    const row = await native("info",{tab,key:crypto.randomUUID()},{shortcuts});
    releaseHost(45000);
    return {engine:row.engine};
  }
  if (action === "language") return {language:await inspect(tab)};
  let s = sessions.get(tab);
  if (action === "setTarget" && s && !s.audio && s.mode !== "original") {
    const mode = s.mode;
    await closeSession(s);
    return runPopup({...m,action:"setMode",mode});
  }
  if (action === "startAudio" || (action === "setMode" && m.mode !== "original")) s = await session(tab,m.target,m.language);
  if (!s) return view(tab);
  try {
    if (action === "startAudio" && !s.audio) {
      s.preparingAudio = true;
      await native("startAudio",s);
      await ensureOffscreen();
      if (!alive(s)) throw new Error(translate("changed"));
      const streamId = await chrome.tabCapture.getMediaStreamId({targetTabId:tab});
      s.audio = true;
      s.displayCaptions = true;
      s.preparingAudio = false;
      const result = await offscreen("start",s,{streamId});
      if (!alive(s)) { await offscreen("stop",s); throw new Error(translate("changed")); }
      if (result?.error) throw new Error(result.error);
      const display=await content(s,{action:"captions",enabled:true});
      s.playerCaptions=display.playerCaptions;
    } else if (action === "displayCaptions" && s.audio) {
      await content(s,{action:"displayCaptions",enabled:m.enabled});
      s.displayCaptions = m.enabled;
    } else if (action === "stopAudio") {
      s.audio = false; s.queue = []; s.playerCaptions = false;
      await offscreen("stop",s).catch(()=>{});
      void releaseOffscreen();
      await native("stopAudio",s);
      await content(s,{action:"captions",enabled:false});
    } else if (action === "setMode" && ["original","bilingual","replace"].includes(m.mode)) {
      s.mode = m.mode; s.reading = undefined;
      if (m.mode === "original") declined.add(tab);
      else { declined.delete(tab); void chrome.storage.local.set({mode:m.mode}); }
      await content(s,{action:"page",mode:m.mode});
      if (m.mode === "original" && s.audio) await native("stopText", s);
    } else if (action === "look") await content(s,{action:"look",look:m.look});
    else if (action === "retry") { notices.delete(tab); await content(s,{action:"retry"}); }
    if (s.mode === "original" && !s.audio) await closeSession(s);
    else badge(s);
    return view(tab);
  } catch (e) { await closeSession(s); throw e; }
}
async function transcribe(s, segment) {
  if (s.audioBusy) {
    if (s.queue.length >= 8) {
      s.queue.shift();
      remember(s.tab, translate("overflow"));
    }
    s.queue.push(segment);
    return;
  }
  s.audioBusy = true;
  try {
    while (s.audio && alive(s) && segment) {
      const result = await native("audio",s,segment);
      if (s.audio && alive(s) && result.text) {
        if (result.notice) remember(s.tab,result.notice);
        await content(s,{action:"line",text:result.text,translation:result.translation || "",turns:result.turns});
      }
      segment = s.queue.shift() || null;
    }
  } catch(e) {
    if (alive(s) && s.audio) { remember(s.tab,e.message); await closeSession(s); }
  } finally { s.audioBusy=false; }
}
chrome.runtime.onMessage.addListener((m,sender,respond) => {
  if (m?.to !== "background") return;
  if (m.action === "visibleImage" && sender.id === chrome.runtime.id) {
    void visibleImage(sender,m.rect).then(value=>respond(value || null),()=>respond(null));
    return true;
  }
  if (m.action === "detached" && sender.url === page("selection.html") + "#" + m.id && sender.id === chrome.runtime.id) {
    respond(detachedSelections.get(m.id) || "");
    detachedSelections.delete(m.id);
    return;
  }
  if (sender.url === page("popup.html") && !sender.tab && Number.isInteger(m.tab)) {
    // Reading the page or asking about the engine does not wait for a running change.
    const job = ["engine","language"].includes(m.action) ? runPopup(m) : enqueue(m.tab,()=>runPopup(m));
    job.then(respond,e=>respond({error:e.message}));
    return true;
  }
  if (sender.url === page("offscreen.html")) {
    const s = sessions.get(m.tab);
    if (!s || !s.audio || s.key !== m.session) return;
    if (m.action === "pcm" && typeof m.pcm === "string" && m.pcm.length < 260000 && Number.isSafeInteger(m.endTimeMs)) {
      void transcribe(s,{pcm16Base64:m.pcm,endTimeMs:m.endTimeMs});
    }
    if (m.action === "ended") { remember(s.tab,translate("disconnected")); void closeSession(s); }
    return;
  }
  const image = m.action === "image" && typeof m.imageBase64 === "string" && m.imageBase64.length <= 240000;
  if ((image || (m.action === "selection" && typeof m.text === "string")) && sender.tab && sender.id === chrome.runtime.id) {
    void (async()=>{
      const {target} = await chosenTarget();
      // Keep native frame well within LengthPrefixedJSON's 256 KiB cap while letting BrowserNativeHost
      // return its localized "Select less text." error whenever UTF-8 exceeds 65,536 bytes.
      const payload = image ? {imageBase64:m.imageBase64} : {text:m.text.slice(0,70000)};
      const shortcuts = noteShortcuts(await currentShortcuts());
      const row = await native(m.action,{tab:sender.tab.id,key:crypto.randomUUID(),target},{...payload,shortcuts});
      respond({translation:row.translation,source:titleFor(row.source),targetTitle:titleFor(row.target),engine:destination(row.engine)});
    })().catch(e=>respond({error:e.message})).finally(()=>releaseHost(45000));
    return true;
  }
  const s = sessions.get(sender.tab?.id);
  if (!s || sender.frameId !== 0 || sender.documentId !== s.document || s.key !== m.session) return;
  if (m.action === "leaving") { void closeSession(s); return; }
  if (m.action === "playerCaptions" && s.audio) { s.playerCaptions = m.showing; return; }
  if (m.action === "reading") {
    s.reading = m.state;
    if (m.state.failed) remember(s.tab,translate("partial")); else if (notices.get(s.tab) === translate("partial")) notices.delete(s.tab);
    badge(s);
    return;
  }
  if (m.action === "translate" && s.mode !== "original" && Array.isArray(m.texts) && m.texts.length && m.texts.length <= 64
      && m.texts.every(text=>typeof text === "string" && text.length <= 1600)) {
    native("texts",s,{texts:m.texts}).then(r=>respond({translations:r.translations}),e=>respond({error:e.message}));
    return true;
  }
});
// A site that changes its address without loading a new document keeps its translation and captions.
// A real navigation ends the document, which disconnects its port below.
chrome.tabs.onUpdated.addListener((tab,change) => {
  if (change.status === "loading" && !sessions.has(tab)) declined.delete(tab);
  if (change.status === "complete") attempt(tab);
});
chrome.tabs.onActivated.addListener(({tabId}) => attempt(tabId));
chrome.tabs.onRemoved.addListener(tab => {
  notices.delete(tab); declined.delete(tab);
  if (sessions.has(tab)) void closeSession(sessions.get(tab));
});
chrome.runtime.onConnect.addListener(port => {
  if (port.sender?.url===page("offscreen.html") && port.name==="patter-audio") {
    audioController=port;
    port.onDisconnect.addListener(()=>{
      if (audioController!==port) return;
      audioController=null;
      for (const s of [...sessions.values()]) {
        if (s.audio) { remember(s.tab,translate("disconnected")); void closeSession(s); }
      }
    });
    return;
  }
  const s=sessions.get(port.sender?.tab?.id);
  if (!s || port.name!=="patter-document:"+s.key || port.sender.documentId!==s.document) { port.disconnect(); return; }
  port.onDisconnect.addListener(()=>{ if (alive(s)) void closeSession(s); });
});
