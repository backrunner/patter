import {languageCodes, targetKey, codeFor, titleFor, preferredCode} from "./languages.js";
import {languageMenu} from "./language-menu.js";
const msg = chrome.i18n.getMessage;
const $ = selector => document.querySelector(selector);
document.documentElement.lang = chrome.i18n.getUILanguage();
for (const node of document.querySelectorAll("[data-i18n]")) node.textContent = msg(node.dataset.i18n);
const capture = $("#capture"), showCaptions = $("#show-captions"), target = $("#language"), always = $("#always"), never = $("#never");
const buttons = [...document.querySelectorAll("[data-mode]")], looks = [...document.querySelectorAll("[name=look]")];
for (const input of looks) { input.ariaLabel = msg(input.value); input.parentElement.title = msg(input.value); }
const everywhere = {origins:["http://*/*","https://*/*"]};
const family = code => code?.split("-")[0];
const ruleKey = code => code === "zh-Hans" || code === "zh-Hant" ? code : family(code);
let tab, site, state, engine, detected, problem = "", busy = false, rules = {always:[],never:[],access:false};

function addLanguage(code) {
  const option = new Option(new Intl.DisplayNames(code,{type:"language"}).of(code),targetKey(code));
  option.lang = code; target.add(option);
}
for (const code of languageCodes) addLanguage(code);
const english = new Intl.DisplayNames("en",{type:"language"});
const menu = languageMenu({select:target,button:$("#language-button"),panel:$("#language-panel"),search:$("#language-search"),list:$("#language-list"),empty:$("#language-empty"),
  names:option=>[titleFor(option.value),english.of(option.lang),option.lang]});
$("#language-search").placeholder = $("#language-search").ariaLabel = msg("searchLanguages");
function render() {
  const translating = !!state && state.mode !== "original", language = state?.reading?.language || detected;
  const same = language && family(language) === family(target.selectedOptions[0]?.lang) &&
    (family(language) !== "zh" || target.value === "Chinese" || language === "zh" || language === target.value);
  // Without a page to work on, the message is all there is to show.
  $("#page-card").hidden = $("#audio-card").hidden = !tab && !!problem;
  capture.textContent = msg(state?.audio ? "stop" : "start");
  capture.classList.toggle("on",!!state?.audio);
  $("#audio-note").textContent = msg(state?.audio ? "audioOn" : "audioOff");
  $("#player-captions").hidden = !state?.playerCaptions || !state.displayCaptions;
  $("#caption-display").hidden = !state?.audio;
  showCaptions.checked = state?.displayCaptions !== false;
  showCaptions.disabled = busy || !state?.audio;
  capture.disabled = busy || !tab;
  target.disabled = busy || !tab || !!state?.audio;
  for (const b of buttons) {
    b.disabled = busy || !tab;
    b.setAttribute("aria-pressed", String(b.dataset.mode === state?.mode));
  }
  const working = translating && !!state.reading?.pending;
  $("#page-source").textContent = language ? titleFor(language) : msg("page");
  $("#page-note").textContent = same ? msg("alreadyTarget",[titleFor(language)]) : "";
  $("#state").hidden = !tab;
  $("#state").className = working ? "busy" : translating || state?.audio ? "on" : "";
  $("#state span").textContent = [msg(working ? "progress" : translating ? "pageTranslated" : "pageOriginal"),state?.audio && msg("captionsOn")].filter(Boolean).join(" · ");
  $("#look-row").hidden = !translating;
  const known = language && !same ? ruleKey(language) : null;
  const on = !!known && rules.access && (rules.always.includes(known) || rules.always.includes(family(language)));
  $("#always-row").hidden = !known;
  if (known) $("#always-row span").textContent = msg("always",[titleFor(known)]);
  always.checked = on;
  $("#always-access").hidden = !known || rules.access;
  $("#never-row").hidden = !on || !site;
  $("#never-row span").textContent = msg("neverSite",[site || ""]);
  never.checked = rules.never.includes(site);
  $("footer").hidden = !tab;
  const from = state?.engine || engine, line = $("#engine");
  line.textContent = !from ? "" : from.exposure === "thisMac" ? msg("engineLocal") : from.exposure === "network" ? msg("engineDevice",[from.provider]) : msg("engineThird",[from.host]);
  $("#engine-row").hidden = !from;
  $("#engine-row").classList.toggle("outside",from?.exposure === "thirdParty");
  $("#engine-row use").setAttribute("href",from?.exposure === "thisMac" ? "#i-mac" : from?.exposure === "network" ? "#i-network" : "#i-cloud");
  $("#status").textContent = problem || state?.notice || "";
  $("#retry").hidden = !translating || !state.reading?.failed;
  $("#problem").hidden = !$("#status").textContent;
  menu.sync();
}
function send(action, extra = {}) {
  return chrome.runtime.sendMessage({to:"background", action, tab:tab.id, target:target.value, language:target.selectedOptions[0]?.lang, ...extra});
}
async function update(action, extra) {
  busy = true; problem = ""; render();
  try {
    const reply = await send(action, extra);
    if (reply.error) throw new Error(reply.error);
    state = reply;
    if (state.target) target.value = state.target;
  } catch (e) { problem = e.message; try { state = await send("status"); } catch {} }
  finally { busy = false; render(); }
}
async function loadRules() {
  const saved = await chrome.storage.local.get(["always","never","look"]);
  rules = {always:saved.always || [],never:saved.never || [],access:await chrome.permissions.contains(everywhere)};
  for (const input of looks) input.checked = input.value === (saved.look || "plain");
}
try {
  const [active] = await chrome.tabs.query({active:true, currentWindow:true});
  if (!active || active.incognito || !/^https?:\/\//i.test(active.url || "")) throw new Error(msg("unavailable"));
  tab = active; site = new URL(active.url).hostname;
  const code = await preferredCode();
  if (!languageCodes.includes(code)) addLanguage(code);
  const saved = await chrome.storage.local.get(["target","targetCode"]);
  if (saved.target && saved.targetCode && !codeFor(saved.target)) addLanguage(saved.targetCode);
  target.value = [...target.options].some(option=>option.value === saved.target) ? saved.target : targetKey(code);
  await loadRules();
  await update("status");
  // These arrive when ready. The controls above already work.
  if (!state?.engine) void send("engine").then(reply=>{ if (reply?.engine) engine = reply.engine; else if (reply?.error && !problem) problem = reply.error; render(); }).catch(()=>{});
  if (!state?.reading?.language) void send("language").then(reply=>{ detected = reply?.language; render(); }).catch(()=>{});
  const shortcut = (await chrome.commands.getAll()).find(c=>c.name === "translate-selection")?.shortcut;
  if (shortcut) { $("#hint kbd").textContent = shortcut; $("#hint").hidden = false; }
} catch (e) { tab = null; problem = e.message; render(); }

target.addEventListener("change", async()=>{
  await chrome.storage.local.set({target:target.value,targetCode:target.selectedOptions[0]?.lang});
  if (state && state.mode !== "original") await update("setTarget"); else render();
});
for (const input of looks) input.addEventListener("change", async()=>{ await chrome.storage.local.set({look:input.value}); await update("look",{look:input.value}); });
always.addEventListener("change", async()=>{
  const raw = state?.reading?.language || detected, code = ruleKey(raw), next = new Set(rules.always);
  if (always.checked) next.add(code); else { next.delete(code); if (code !== family(raw)) next.delete(family(raw)); }
  // Chrome may close this popup while it asks, so save the rule first. It does nothing without access.
  const saved = chrome.storage.local.set({always:[...next]});
  const asked = always.checked && !rules.access ? chrome.permissions.request(everywhere) : null;
  await saved;
  if (asked && !await asked.catch(()=>false)) await chrome.storage.local.set({always:rules.always});
  if (!next.size) await chrome.permissions.remove(everywhere).catch(()=>{});
  await loadRules(); render();
});
never.addEventListener("change", async()=>{
  const next = new Set(rules.never);
  if (never.checked) next.add(site); else next.delete(site);
  await chrome.storage.local.set({never:[...next]});
  await loadRules(); render();
});
chrome.runtime.onMessage.addListener((message,sender)=>{
  if (message?.to !== "background" || sender.tab?.id !== tab?.id || sender.frameId !== 0 || !state) return;
  if (message.action === "playerCaptions" && state.audio) { state.playerCaptions = message.showing; render(); }
  if (message.action === "reading" && state.mode !== "original") {
    state.reading = message.state;
    state.notice = message.state.failed ? msg("partial") : state.notice === msg("partial") ? "" : state.notice;
    render();
  }
});
capture.addEventListener("click", ()=>update(state?.audio ? "stopAudio" : "startAudio"));
showCaptions.addEventListener("change", ()=>update("displayCaptions",{enabled:showCaptions.checked}));
$("#retry").addEventListener("click", ()=>update("retry"));
for (const button of buttons) button.addEventListener("click", ()=>update("setMode", {mode:button.dataset.mode}));
