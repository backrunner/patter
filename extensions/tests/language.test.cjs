// Run with: node --test extensions/tests/language.test.cjs
const test = require("node:test"), assert = require("node:assert/strict"), fs = require("node:fs"), path = require("node:path");
// The file is a classic content script, so evaluate it the way Chrome does.
(0,eval)(fs.readFileSync(path.join(__dirname,"../chrome/language.js"),"utf8"));
const {normalize,page,needs,split,sentence,covers} = globalThis.patterLanguage;
const never = async()=>{ throw Error("the detector should not be needed"); };
const says = (code,percentage=99,reliable=true) => async()=>({code,percentage,reliable});

test("tags are reduced to the languages the engine knows",()=>{
  for (const [tag,code] of [["en-US","en"],["zh-CN","zh-Hans"],["zh_TW","zh-Hant"],["zh-Hans-HK","zh-Hans"],["zh","zh"],["iw","he"],["und",null],["",null],["x-default",null]]) assert.equal(normalize(tag),code,tag);
  assert.ok(covers("zh","zh-Hant") && !covers("zh-Hans","zh-Hant") && covers("en","en"));
});
test("page language comes from the text, not a wrong declaration",async()=>{
  assert.equal(await page("图书馆周五开放，欢迎大家来借书。","en",never),"zh-Hans");
  assert.equal(await page("圖書館週五開放，歡迎大家來借書。","en",never),"zh-Hant");
  assert.equal(await page("図書館は金曜日に開きます。","en",never),"ja");
  assert.equal(await page("도서관은 금요일에 문을 엽니다.","en",never),"ko");
  assert.equal(await page("使用 GitHub Actions 部署 React Native 应用到 App Store 的完整教程","en",never),"zh-Hans");
  assert.equal(await page("La bibliothèque ouvre vendredi.","en",says("fr")),"fr");
  assert.equal(await page("Библиотека открывается в пятницу.","en",says("ru")),"ru");
});
test("an unsure detector defers to a plausible declaration",async()=>{
  assert.equal(await page("Tab one tab two","de",says("nl",40,false)),"de");
  assert.equal(await page("Tab one tab two","ja",says("nl",40,false)),"nl");
  assert.equal(await page("12:30 — 14:00","fr",never),"fr");
});
test("text in another writing system needs no detector",async()=>{
  const context = {page:"en",target:"zh"};
  assert.equal(await needs("The library opens on Friday.",context,never),true);
  assert.equal(await needs("Day",context,never),true);
  assert.equal(await needs("图书馆周五开放。",context,never),false);
  assert.equal(await needs("図書館は金曜日に開きます。",context,never),true);
  assert.equal(await needs("المكتبة مفتوحة للجميع.",context,never),true);
});
test("numbers, addresses and symbols are left alone",async()=>{
  for (const text of ["2026-12-23","$1,299.00","https://example.com/library","reader@example.com","@reader","→ 42%","A","package.json"]) {
    assert.equal(await needs(text,{page:"en",target:"zh"},never),false,text);
  }
});
test("names inside text already in the target language do not trigger translation",async()=>{
  const context = {page:"zh-Hans",target:"zh-Hans"};
  assert.equal(await needs("使用 GitHub Actions 部署应用",context,never),false);
  assert.equal(await needs("iPhone Pro",context,never),false);
  assert.equal(await needs("他说：The library will be open on Friday for every reader in town. 然后离开。",context,never),true);
  assert.equal(await needs("The library opens on Friday.",context,never),true);
});
test("kanji titles follow the page",async()=>{
  assert.equal(await needs("東京大学",{page:"ja",target:"zh-Hans"},never),true);
  assert.equal(await needs("東京大学",{page:"ja",target:"ja"},never),false);
  assert.equal(await needs("北京大学",{page:"zh-Hans",target:"ja"},never),true);
});
test("Chinese converts between written forms only when they differ",async()=>{
  assert.equal(await needs("圖書館準備開門",{page:"en",target:"zh-Hans"},never),true);
  assert.equal(await needs("图书馆准备开门",{page:"en",target:"zh-Hans"},never),false);
  assert.equal(await needs("图书馆准备开门",{page:"en",target:"zh-Hant"},never),true);
  assert.equal(await needs("圖書館準備開門",{page:"zh-Hant",target:"zh"},never),false);
});
test("languages that share an alphabet use the detector for long text and the page for short text",async()=>{
  const context = {page:"fr",target:"en"};
  assert.equal(await needs("Ouvert vendredi",context,never),true);
  assert.equal(await needs("The library opens on Friday for every reader in town.",context,says("en")),false);
  assert.equal(await needs("La bibliothèque ouvre vendredi pour tous les lecteurs.",context,says("fr")),true);
  assert.equal(await needs("La bibliothèque ouvre vendredi pour tous les lecteurs.",context,says("en",55,false)),true);
  assert.equal(await needs("Settings",{page:"zh-Hans",target:"en"},never),false);
  assert.equal(await needs("Offen am Freitag",{page:"fr",lang:"de",target:"de"},never),false);
});
test("understood languages are skipped unless the page itself is in one",async()=>{
  assert.equal(await needs("The library opens on Friday.",{page:"ja",target:"zh-Hans",known:["en"]},says("en")),false);
  assert.equal(await needs("The library opens on Friday.",{page:"en",target:"zh-Hans",known:["en"]},says("en")),true);
});
test("long passages split at sentence ends without breaking characters",()=>{
  const text = "The library opens on Friday. ".repeat(80).trim(), parts = split(text);
  assert.ok(parts.length > 1 && parts.every(p=>p.length <= 1100 && p.endsWith(".")));
  assert.equal(parts.join(" "),text);
  const rare = "A" + "𐌰".repeat(840);
  assert.ok(split(rare).every(p=>p.length <= 1100 && p.isWellFormed()));
  assert.equal(split(rare).join(""),rare);
});
test("labels are not sentences",()=>{
  assert.ok(sentence("The library opens on Friday.") && sentence("图书馆周五开放欢迎大家"));
  assert.ok(!sentence("Sign in") && !sentence("登录") && !sentence("2026 · 12 · 23 · 4 · 5"));
});
