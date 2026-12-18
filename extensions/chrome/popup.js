const msg = chrome.i18n.getMessage;
document.documentElement.lang = chrome.i18n.getUILanguage();
for (const node of document.querySelectorAll("[data-i18n]")) node.textContent = msg(node.dataset.i18n);
const capture = document.querySelector("#capture");
const showCaptions = document.querySelector("#show-captions");
const target = document.querySelector("#language");
const status = document.querySelector("#status");
const buttons = [...document.querySelectorAll("[data-mode]")];
let tab, state, busy = false;
const languageCodes = ["en","zh","zh-Hans","zh-Hant","ja","ko","es","fr","de","it","pt","ru","nl","pl","uk","vi","th","ar","hi","id","tr","sv","da","fi","el","he","ro","cs","hu","ms","fa","fil","bn","ta","ur"];
const english = new Intl.DisplayNames("en",{type:"language"});
function targetKey(code) {
  return code === "zh-Hans" || code === "zh-Hant" ? code : english.of(code);
}
function addLanguage(code) {
  const option = new Option(new Intl.DisplayNames(code,{type:"language"}).of(code),targetKey(code));
  option.lang=code; target.add(option);
}
for (const code of languageCodes) addLanguage(code);
function render() {
  capture.textContent = msg(state?.audio ? "stop" : "start");
  document.querySelector("#player-captions").hidden = !state?.playerCaptions || !state.displayCaptions;
  document.querySelector("#caption-display").hidden = !state?.audio;
  showCaptions.checked = state?.displayCaptions !== false;
  showCaptions.disabled = busy || !state?.audio;
  capture.disabled = busy || !tab;
  target.disabled = busy || !tab || !!state?.audio || state?.mode !== "original";
  for (const b of buttons) {
    b.disabled = busy || !tab;
    b.setAttribute("aria-pressed", String(b.dataset.mode === state?.mode));
  }
}
async function send(action, extra = {}) {
  return chrome.runtime.sendMessage({to:"background", action, tab:tab.id, target:target.value, language:target.selectedOptions[0]?.lang, ...extra});
}
async function update(action, extra) {
  busy = true; status.textContent = ""; render();
  try {
    const reply = await send(action, extra);
    if (reply.error) throw new Error(reply.error);
    state = reply;
    status.textContent = state.notice || "";
    if (state.target) target.value = state.target;
  } catch (e) { status.textContent = e.message; }
  finally { busy = false; render(); }
}
try {
  const [active] = await chrome.tabs.query({active:true, currentWindow:true});
  if (!active || active.incognito || !/^https?:\/\//i.test(active.url || "")) throw new Error(msg("unavailable"));
  tab = active;
  const preferred = await chrome.i18n.getAcceptLanguages();
  const locale = new Intl.Locale(preferred[0] || chrome.i18n.getUILanguage());
  const code = locale.language === "zh" ? "zh-" + locale.maximize().script : locale.language;
  if (!languageCodes.includes(code)) addLanguage(code);
  const saved = (await chrome.storage.local.get("target")).target;
  target.value = [...target.options].some(option=>option.value===saved) ? saved : targetKey(code);
  await update("status");
} catch (e) { tab = null; status.textContent = e.message; render(); }
target.addEventListener("change", () => chrome.storage.local.set({target:target.value}));
chrome.runtime.onMessage.addListener((message,sender) => {
  if (message.to === "background" && message.action === "playerCaptions" && sender.tab?.id === tab?.id && sender.frameId === 0 && state?.audio) {
    state.playerCaptions = message.showing;
    render();
  }
});
capture.addEventListener("click", () => update(state?.audio ? "stopAudio" : "startAudio"));
showCaptions.addEventListener("change", () => update("displayCaptions",{enabled:showCaptions.checked}));
for (const button of buttons) button.addEventListener("click", () => update("setMode", {mode:button.dataset.mode}));
