// Languages the popup offers, and what the background uses when no popup is open.
export const languageCodes = ["en","zh","zh-Hans","zh-Hant","ja","ko","es","fr","de","it","pt","ru","nl","pl","uk","vi","th","ar","hi","id","tr","sv","da","fi","el","he","ro","cs","hu","ms","fa","fil","bn","ta","ur"];
const english = new Intl.DisplayNames("en",{type:"language"});
/** The name Patter uses for a language. */
export const targetKey = code => code === "zh-Hans" || code === "zh-Hant" ? code : english.of(code);
export function codeFor(key) {
  return languageCodes.find(code=>targetKey(code) === key) || (/^[a-z]{2,3}(-\w+)?$/i.test(key || "") ? key : null);
}
/** A language's name in the browser's own language. */
export function titleFor(key) {
  const code = codeFor(key);
  if (!code) return key || "";
  try { return new Intl.DisplayNames(chrome.i18n.getUILanguage(),{type:"language"}).of(code); } catch { return key; }
}
export async function preferredCode() {
  const [first] = await chrome.i18n.getAcceptLanguages();
  const locale = new Intl.Locale((first || chrome.i18n.getUILanguage() || "en").replace(/_/g,"-"));
  return locale.language === "zh" ? "zh-" + locale.maximize().script : locale.language;
}
/** The saved language, or the browser's first one. */
export async function chosenTarget() {
  const {target,targetCode} = await chrome.storage.local.get(["target","targetCode"]);
  const code = target ? codeFor(target) || targetCode : null;
  if (code) return {target,language:code};
  const preferred = await preferredCode();
  return {target:targetKey(preferred),language:preferred};
}
