// Decides what language a page is in and which of its passages need translating.
// Writing systems settle most cases without a detector. Chrome's built-in one is
// asked only for alphabets that many languages share.
(() => {
  if (globalThis.patterLanguage) return;
  const scripts = [
    ["latin",/\p{Script=Latin}/u],["han",/\p{Script=Han}/u],["kana",/[\p{Script=Hiragana}\p{Script=Katakana}]/u],["hangul",/\p{Script=Hangul}/u],
    ["cyrillic",/\p{Script=Cyrillic}/u],["arabic",/\p{Script=Arabic}/u],["greek",/\p{Script=Greek}/u],["hebrew",/\p{Script=Hebrew}/u],
    ["thai",/\p{Script=Thai}/u],["devanagari",/\p{Script=Devanagari}/u],["bengali",/\p{Script=Bengali}/u],["tamil",/\p{Script=Tamil}/u]
  ];
  const writing = {ja:["han","kana"],zh:["han"],ko:["hangul"],ru:["cyrillic"],uk:["cyrillic"],bg:["cyrillic"],be:["cyrillic"],sr:["cyrillic","latin"],mk:["cyrillic"],
    kk:["cyrillic"],mn:["cyrillic"],ar:["arabic"],fa:["arabic"],ur:["arabic"],el:["greek"],he:["hebrew"],yi:["hebrew"],th:["thai"],hi:["devanagari"],mr:["devanagari"],
    ne:["devanagari"],bn:["bengali"],ta:["tamil"]};
  const only = {hangul:"ko",greek:"el",hebrew:"he",thai:"th",bengali:"bn",tamil:"ta"};
  const usual = {latin:"en",cyrillic:"ru",arabic:"ar",devanagari:"hi"};
  // Letters per word where spaces do not mark words.
  const perWord = {han:1.7,kana:2.6,thai:4};
  // Frequent characters whose two written forms differ, simplified then traditional.
  const pairs = "们們这這个個国國来來时時会會说說对對为為过過还還发發经經学學动動现現开開关關问問题題没沒与與进進种種从從后後无無话話电電长長书書见見两兩样樣车車东東门門间間实實点點机機业業产產义義亲親头頭让讓认認识識语語读讀写寫谁誰请請谢謝该該应應当當数數变變边邊连連运運远遠选選达達报報热熱爱愛带帶场場单單汉漢万萬亿億争爭华華协協团團图圖处處备備复復头頭奖獎专專导導将將层層岁歲币幣库庫张張录錄总總态態战戰护護担擔据據换換损損权權条條杀殺极極构構标標树樹桥橋检檢楼樓气氣汇匯济濟满滿灵靈环環疗療监監盘盤码碼确確离離离離竞競级級纪紀约約红紅纸紙线線组組细細终終结結给給络絡统統继繼绩績续續维維网網罗羅职職联聯脑腦节節药藥虑慮术術补補装裝觉覺观觀规規视視览覽计計订訂议議讨討训訓记記讲講许許论論设設访訪证證评評词詞译譯试試详詳误誤调調财財责責败敗货貨质質贸貿费費资資赛賽轻輕轮輪软軟较較输輸办辦难難雾霧静靜预預领領频頻颜顏风風飞飛饭飯馆館马馬验驗鱼魚鸟鳥黄黃龙龍";
  const simplified = new Set(), traditional = new Set();
  for (let i=0,all=[...pairs];i+1<all.length;i+=2) if (all[i]!==all[i+1]) { simplified.add(all[i]); traditional.add(all[i+1]); }

  // Modern Japanese uses these simplified forms too, so they say nothing against Japanese.
  const shared = new Set("国来会学点数万争与写条装担将当楼静体声号区双断参");

  const aliases = {iw:"he",in:"id",tl:"fil",nb:"no",nn:"no",ji:"yi",cmn:"zh"};
  function normalize(tag) {
    if (!tag || typeof tag !== "string") return null;
    const parts = tag.trim().replace(/_/g,"-").split("-"), base = aliases[parts[0].toLowerCase()] || parts[0].toLowerCase();
    if (!/^[a-z]{2,3}$/.test(base) || base === "und" || base === "zxx" || base === "mul") return null;
    if (base !== "zh") return base;
    const rest = parts.slice(1).map(p=>p.toLowerCase());
    if (rest.includes("hant") || (!rest.includes("hans") && rest.some(p=>["tw","hk","mo"].includes(p)))) return "zh-Hant";
    return rest.includes("hans") || rest.some(p=>["cn","sg"].includes(p)) ? "zh-Hans" : "zh";
  }
  const base = code => code?.split("-")[0];
  const scriptsOf = code => writing[base(code)] || ["latin"];
  // Plain "zh" stands for either form.
  const covers = (wanted,code) => !!code && base(wanted) === base(code) && (base(code) !== "zh" || wanted === "zh" || code === "zh" || wanted === code);

  function scriptOf(char) {
    const c = char.codePointAt(0);
    if (c < 0x250) return (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 0xC0 && c !== 0xD7 && c !== 0xF7) || c === 0xAA || c === 0xBA ? "latin" : null;
    if (c >= 0x4E00 && c <= 0x9FFF) return "han";
    if (c >= 0x3041 && c <= 0x30FF && c !== 0x30FB && c !== 0x30FC) return "kana";
    if (c >= 0xAC00 && c <= 0xD7A3) return "hangul";
    if (!/\p{L}/u.test(char)) return null;
    for (const [name,test] of scripts) if (test.test(char)) return name;
    return "other";
  }
  const noise = /(?:https?:\/\/|www\.)\S+|\S+@\S+\.\S+|(?<![\p{L}\p{N}])[@#][\p{L}\p{N}_.-]+|\b[\w-]+(?:\.[\w-]+)*\.(?:com|org|net|io|dev|app|js|ts|py|json|html|css|md|txt|zip|dmg|png|jpg)\b/giu;
  /** Words per writing system, in order, for the first part of a passage. */
  function profile(text,limit=1200) {
    const words = [], total = {}, letters = {};
    let last = null, simple = 0, full = 0, chinese = 0;
    const clean = text.slice(0,limit).replace(noise," ");
    for (const char of clean) {
      const script = scriptOf(char);
      if (!script) { if (!/[\p{M}'’-]/u.test(char)) last = null; continue; }
      letters[script] = (letters[script] || 0) + 1;
      const step = perWord[script] ? 1/perWord[script] : script === last ? 0 : 1;
      if (script === last) words[words.length-1].size += step; else words.push({script,size:step});
      total[script] = (total[script] || 0) + step;
      if (script === "han") { if (simplified.has(char)) { simple++; if (!shared.has(char)) chinese++; } else if (traditional.has(char)) full++; }
      last = script;
    }
    return {words,total,letters,simple,full,chinese,clean};
  }
  function eastAsian(p,prior) {
    const {han=0,kana=0} = p.letters;
    if (kana > 1 || (kana && (base(prior) === "ja" || kana/(han+kana) >= .25))) return "ja";
    // Short titles in Japanese often have no kana.
    if (base(prior) === "ja" && !p.chinese) return "ja";
    return p.full > p.simple ? "zh-Hant" : p.simple > p.full ? "zh-Hans" : base(prior) === "zh" ? prior : "zh";
  }
  function detect(text) {
    return new Promise(resolve=>{
      try { chrome.i18n.detectLanguage(text,result=>{ void chrome.runtime?.lastError; resolve(read(result)); }); }
      catch { resolve(null); }
    });
  }
  function read(result) {
    const top = result?.languages?.[0], code = normalize(top?.language);
    return code ? {code,percentage:top.percentage,reliable:!!result.isReliable} : null;
  }

  /** The language most of a page is written in. The text outranks what the page declares. */
  async function page(sample,declared,ask=detect) {
    const p = profile(sample,6000), stated = normalize(declared);
    const order = Object.entries(p.total).sort((a,b)=>b[1]-a[1]);
    if (!order.length) return stated;
    const sum = order.reduce((n,[,v])=>n+v,0), cjk = (p.total.han || 0) + (p.total.kana || 0);
    // Product names and code make Latin words common on pages in other scripts.
    if (cjk >= sum*.3) return eastAsian(p,stated);
    let [top] = order[0];
    const other = order.find(([name])=>name !== "latin");
    if (top === "latin" && other && other[1] >= sum*.3) top = other[0];
    if (only[top]) return only[top];
    if (top === "other") return stated;
    const found = await ask(p.clean.slice(0,4000));
    const fits = code => code && scriptsOf(code).includes(top);
    if (found?.reliable && fits(found.code)) return found.code;
    if (fits(stated)) return stated;
    return fits(found?.code) ? found.code : usual[top] || null;
  }

  /** Whether a passage should be translated. `context` is {page, lang, target, known}. */
  async function needs(text,context,ask=detect) {
    const {target} = context, prior = normalize(context.lang) || context.page;
    // Someone who translates a page they could read wants it translated.
    const familiar = [target,...(context.known || []).filter(code=>!covers(code,context.page))];
    const read = code => familiar.some(wanted=>covers(wanted,code));
    const p = profile(text);
    if (!p.words.length) return false;
    if (Object.values(p.letters).reduce((a,b)=>a+b,0) === 1 && p.letters.latin) return false;
    const allowed = new Set(familiar.flatMap(scriptsOf));
    let foreign = 0, sum = 0, run = 0, longest = 0, latinOnly = true;
    for (const {script,size} of p.words) {
      sum += size;
      if (allowed.has(script)) { run = 0; continue; }
      foreign += size; run += size; longest = Math.max(longest,run);
      if (script !== "latin") latinOnly = false;
    }
    if (foreign === sum) {
      // On a page already in the target language, a lone Latin word or two is a name.
      return !(latinOnly && read(prior) && sum < 3);
    }
    if (foreign && (latinOnly ? foreign/sum > .5 || longest >= 8 : foreign/sum > .3 || longest >= 4)) return true;

    const cjk = (p.letters.han || 0) + (p.letters.kana || 0), sized = Object.entries(p.total).filter(([name])=>allowed.has(name)).sort((a,b)=>b[1]-a[1]);
    const [script] = sized[0];
    if (cjk && (script === "han" || script === "kana")) {
      const code = eastAsian(p,prior);
      if (code === "ja" || base(target) !== "zh") return !read(code);
      if (target === "zh") return false;
      return target === "zh-Hans" ? p.full > 0 || (!p.simple && prior === "zh-Hant") : p.simple > 0 || (!p.full && prior === "zh-Hans");
    }
    if (only[script]) return !read(only[script]);
    const fallback = prior && scriptsOf(prior).includes(script) ? prior : usual[script];
    if (!fallback) return true;
    const size = p.letters[script];
    if (size < 24) return !read(fallback);
    const found = await ask(p.clean.slice(0,600));
    const certain = found?.reliable && scriptsOf(found.code).includes(script) && (base(found.code) === base(fallback) || found.percentage >= (size < 60 ? 90 : 60));
    return !read(certain ? found.code : fallback);
  }

  /** A run of text long enough to be a sentence rather than a label. */
  function sentence(text) {
    const p = profile(text,240);
    return p.words.reduce((n,w)=>n+w.size,0) >= 5;
  }
  /** Splits a long passage at sentence ends, then at spaces, never inside a character. */
  function split(text,limit=1100) {
    const parts = [];
    let rest = text.trim();
    while (rest.length > limit) {
      const head = rest.slice(0,limit);
      let end = 0;
      for (const match of head.matchAll(/[.!?…](?=\s)|[。！？]|\n/gu)) end = match.index + match[0].length;
      if (end < limit/3) end = Math.max(head.search(/\s+\S*$/u),0);
      if (end <= 0) end = /[\uD800-\uDBFF]/.test(head[limit-1]) ? limit-1 : limit;
      parts.push(rest.slice(0,end).trimEnd());
      rest = rest.slice(end).trimStart();
    }
    if (rest) parts.push(rest);
    return parts;
  }
  globalThis.patterLanguage = {normalize,base,covers,profile,page,needs,sentence,split,read};
})();
