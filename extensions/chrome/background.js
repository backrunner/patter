const sessions = new Map();
const operations = new Map();
const pending = new Map();
const notices = new Map();
const page = name => chrome.runtime.getURL(name);
const translate = key => chrome.i18n.getMessage(key);
let host, audioController, offscreenTransition=Promise.resolve();

function remember(tab, message) {
  notices.set(tab, message);
  if (notices.size > 64) notices.delete(notices.keys().next().value);
}
function alive(s) { return sessions.get(s.tab) === s; }
function view(tab) {
  const s = sessions.get(tab);
  return {mode:s?.mode || "original", audio:!!s?.audio, displayCaptions:s?.displayCaptions !== false,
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
async function closeSession(s) {
  if (!alive(s)) return;
  sessions.delete(s.tab);
  s.audio = false; s.buffer = null;
  if (s.document) void content(s,{action:"close"}).catch(()=>{});
  await offscreen("stop",s).catch(()=>{});
  void releaseOffscreen();
  if (host) {
    try { await native("close",s); } catch {}
    if (!sessions.size && !pending.size && host) { const old = host; host = null; old.disconnect(); }
  }
  if (!sessions.has(s.tab)) void chrome.action.setBadgeText({tabId:s.tab,text:""}).catch(()=>{});
}
async function session(tab,target,language) {
  const existing = sessions.get(tab);
  if (existing) return existing;
  const location = await chrome.tabs.get(tab);
  if (!location.active || location.incognito || !/^https?:\/\//i.test(location.url || "")) throw new Error(translate("unavailable"));
  const s = {tab,key:crypto.randomUUID(),target,mode:"original",audio:false,buffer:null,document:null};
  sessions.set(tab,s); notices.delete(tab);
  try {
    const title=(location.title || "").trim();
    await native("open",s,{name:/^https?:/i.test(title) ? "" : title.slice(0,100)});
    if (!alive(s)) throw new Error(translate("changed"));
    const [result] = await chrome.scripting.executeScript({target:{tabId:tab},files:["content.js"]});
    s.document = result.documentId;
    if (!alive(s)) throw new Error(translate("changed"));
    await content(s,{action:"bind",language});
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
async function runPopup(m) {
  const {action,tab} = m;
  if (action === "status") return view(tab);
  let s = sessions.get(tab);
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
      s.audio = false; s.buffer = null; s.playerCaptions = false;
      await offscreen("stop",s).catch(()=>{});
      void releaseOffscreen();
      await native("stopAudio",s);
      await content(s,{action:"captions",enabled:false});
    } else if (action === "setMode" && ["original","bilingual","replace"].includes(m.mode)) {
      s.mode = m.mode;
      await content(s,{action:"page",mode:m.mode});
      if (m.mode === "original" && s.audio) await native("stopText", s);
    }
    if (s.mode === "original" && !s.audio) await closeSession(s);
    else await chrome.action.setBadgeText({tabId:tab,text:s.audio ? "CC" : "文"});
    return view(tab);
  } catch (e) { await closeSession(s); throw e; }
}
async function transcribe(s, segment) {
  if (s.audioBusy) {
    if (s.buffer) remember(s.tab,translate("overflow"));
    s.buffer = segment; return;
  }
  s.audioBusy = true;
  try {
    while (s.audio && alive(s) && segment) {
      const result = await native("audio",s,segment);
      if (s.audio && alive(s) && result.text) {
        if (result.notice) remember(s.tab,result.notice);
        await content(s,{action:"line",text:result.text,translation:result.translation || "",turns:result.turns});
      }
      segment=s.buffer; s.buffer=null;
    }
  } catch(e) {
    if (alive(s) && s.audio) { remember(s.tab,e.message); await closeSession(s); }
  } finally { s.audioBusy=false; }
}
chrome.runtime.onMessage.addListener((m,sender,respond) => {
  if (m?.to !== "background") return;
  if (sender.url === page("popup.html") && !sender.tab && Number.isInteger(m.tab)) {
    const job = (operations.get(m.tab) || Promise.resolve()).catch(()=>{}).then(()=>runPopup(m));
    operations.set(m.tab,job);
    job.then(respond,e=>respond({error:e.message})).finally(()=>{ if (operations.get(m.tab)===job) operations.delete(m.tab); });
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
  const s = sessions.get(sender.tab?.id);
  if (!s || sender.frameId !== 0 || sender.documentId !== s.document || s.key !== m.session) return;
  if (m.action === "leaving") { void closeSession(s); return; }
  if (m.action === "playerCaptions" && s.audio) { s.playerCaptions = m.showing; return; }
  if (m.action === "translate" && s.mode !== "original" && typeof m.text === "string" && m.text.length <= 1600) {
    native("text",s,{text:m.text}).then(r=>respond({translation:r.translation}),e=>{
      remember(s.tab,translate("partial")); respond({error:e.message});
    });
    return true;
  }
});
chrome.tabs.onUpdated.addListener((tab,change) => {
  if ((change.status === "loading" || change.url) && sessions.has(tab)) void closeSession(sessions.get(tab));
});
chrome.tabs.onRemoved.addListener(tab => {
  notices.delete(tab);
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
