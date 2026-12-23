// Translates the page in place. One pruned walk finds the passages, only those near the
// viewport are read and measured, and requests carry several passages at a time.
(() => {
  if (globalThis.patterReader) return;
  const {needs,page:pageLanguage,sentence,split,normalize} = globalThis.patterLanguage;
  const prose = "p,h1,h2,h3,h4,h5,h6,li,blockquote,figcaption,caption,td,th,dt,dd,[role=paragraph],[role=heading]";
  const readingRoots = "main,article,section,[role=main],[role=article]";
  const containers = "div,ul,ol,dl,table,tbody,thead,tfoot,tr,figure,header,footer,aside,hgroup,center,address,body";
  const blocks = `${prose},${readingRoots},${containers}`;
  const nested = "div,main,article,section,ul,ol,dl,table," + prose;
  const literalTags = "code,kbd,samp";
  const excluded = [
    "nav,form,input,textarea,select,button,label,summary,pre,script,style,noscript,template,svg,math,canvas,video,audio,iframe,object",
    "body > header :is(ol,ul),[role=banner] :is(ol,ul),.breadcrumb,.breadcrumbs,[itemtype$='/BreadcrumbList']",
    "[contenteditable]:not([contenteditable=false i]),[translate=no i],.notranslate,.sr-only,.visually-hidden,[inert],[hidden],[aria-hidden=true i]",
    "details:not([open]),[role=navigation],[role=menu],[role=menubar],[role=menuitem],[role=toolbar],[role=tablist]",
    "[role=button],[role=textbox],[role=combobox],[role=listbox],[role=slider],[role=switch],[role=checkbox],[role=radio],[role=search],[role=status],[role=alert],[data-patter-owned]"
  ].join(",");
  const protectedNodes = excluded + "," + literalTags;
  const looks = {
    plain:"", muted:"opacity: .68 !important;",
    line:"text-decoration: underline dotted 1px !important; text-underline-offset: .28em !important;",
    bar:"border-inline-start: 2px solid currentColor !important; padding-inline-start: .55em !important;"
  };
  // Only rows containing our annotation change layout. Removing it restores
  // the site's cascade, including any styles it changed during translation.
  const layoutSheet = new CSSStyleSheet();
  layoutSheet.replaceSync(`
    :has(> [data-patter-owned="translation"][data-patter-row]) { flex-wrap: wrap !important; }
    :has(> [data-patter-owned="translation"][data-patter-clamp]) { -webkit-line-clamp: unset !important; }
  `);

  let run = null, mode = "original", options = {}, request, notify;
  // Translations of this document, so switching between display modes costs nothing.
  const memory = new Map();
  let memoryKey = "";

  function visibleText(node) {
    let parent = node.parentElement;
    // A display:contents span has no box, but its text can still be painted.
    while (parent && getComputedStyle(parent).display === "contents") {
      if (getComputedStyle(parent).visibility !== "visible") return false;
      parent = parent.parentElement;
    }
    return parent?.checkVisibility({checkOpacity:true, checkVisibilityCSS:true, contentVisibilityAuto:true});
  }
  function passage(block) {
    const nodes = [], fragments = [""], literals = [];
    const walk = document.createTreeWalker(block, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
      acceptNode(node) {
        if (node.parentElement.closest(literalTags)) return NodeFilter.FILTER_REJECT;
        if (node.nodeType === Node.TEXT_NODE) return NodeFilter.FILTER_ACCEPT;
        if (node.matches(blocks) || node.matches(excluded)) return NodeFilter.FILTER_REJECT;
        return node.localName === "br" || node.matches(literalTags) ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
      }
    });
    while (walk.nextNode()) {
      const node = walk.currentNode;
      if (!visibleText(node)) continue;
      if (node.nodeType === Node.ELEMENT_NODE && node.matches(literalTags)) {
        const children = document.createTreeWalker(node,NodeFilter.SHOW_TEXT);
        let text = "";
        while (children.nextNode()) {
          const child = children.currentNode;
          if (!child.parentElement.closest(excluded) && visibleText(child)) text += child.data;
        }
        if (text.trim()) { literals.push({node,text}); nodes.push(node); fragments.push(""); }
        continue;
      }
      let text = "\n";
      if (node.nodeType === Node.TEXT_NODE) {
        text = node.data;
        if (getComputedStyle(node.parentElement).whiteSpaceCollapse === "collapse") {
          text = text.replace(/[\t\n\r\f ]+/g," ");
          if (fragments[fragments.length - 1].endsWith(" ")) text = text.replace(/^ /,"");
        }
        if (text.trim()) nodes.push(node);
      }
      fragments[fragments.length - 1] += text;
    }
    return {nodes, fragments, literals, text:fragments.join("")};
  }
  const readable = p => p.nodes.length && p.text.trim() && (!p.literals.length || /[\p{L}\p{N}]/u.test(p.text));
  const signature = p => readable(p) ? p.text.trim() + "\0" + p.literals.map(l=>l.text).join("\0") : "";

  // A model may move a placeholder with the word it describes. Use the result
  // only if each original occurs exactly once; never send a literal to MT.
  function restoreLiterals(value, markers, literals) {
    const positions = [];
    for (const [i, marker] of markers.entries()) {
      const start = value.indexOf(marker);
      if (start < 0 || value.indexOf(marker,start + marker.length) >= 0) return null;
      positions.push({start,end:start + marker.length,literal:literals[i]});
    }
    const parts = [];
    let offset = 0;
    for (const {start,end,literal} of positions.sort((a,b)=>a.start-b.start)) {
      parts.push(value.slice(offset,start),literal);
      offset = end;
    }
    parts.push(value.slice(offset));
    return parts;
  }

  // Reading styles for a whole batch first and writing afterwards avoids a layout per passage.
  function placement(block, nodes) {
    let tail = nodes[nodes.length - 1];
    while (tail.parentNode !== block) tail = tail.parentNode;
    const style = getComputedStyle(block), clamp = style.webkitLineClamp !== "none";
    if (/flex|grid/.test(style.display)) {
      if (tail instanceof HTMLElement && !tail.matches("a") && nodes.every(node => tail.contains(node))
          && !/flex|grid/.test(getComputedStyle(tail).display) && !clamp) return note => tail.append(note);
      if (style.display.includes("grid")) return note => {
        if (clamp) note.dataset.patterClamp = "";
        note.style.setProperty("grid-column","1 / -1","important"); tail.after(note);
      };
      if (style.flexDirection.startsWith("row")) return note => {
        if (clamp) note.dataset.patterClamp = "";
        note.dataset.patterRow = ""; note.style.setProperty("flex","0 0 100%","important"); tail.after(note);
      };
    }
    // Keep a parent's translation with its text, above any nested list or table.
    return note => { if (clamp) note.dataset.patterClamp = ""; tail.after(note); };
  }
  function annotation(parts) {
    const note = document.createElement("span"); note.dataset.patterOwned = "translation";
    note.style.cssText = `
      all: unset !important; display: block !important; margin-block-start: .2em !important;
      max-inline-size: 100% !important; white-space: normal !important; overflow-wrap: anywhere !important;
      text-transform: none !important; text-align: start !important; unicode-bidi: isolate !important;
      ${looks[options.look] || ""}`;
    if (options.language) note.lang = options.language;
    note.dir = "auto";
    for (const part of parts) {
      if (typeof part === "string") { note.append(part); continue; }
      const literal = document.createElement(part.node.localName);
      literal.textContent = part.text;
      note.append(literal);
    }
    return note;
  }
  function restore(row) {
    row.extra?.remove(); row.extra = null;
    for (const change of row.edits) if (change.node.data === change.applied) change.node.data = change.before;
    row.edits = []; row.done = row.failed = row.stale = row.busy = false; row.tries = 0; row.applied = null; row.revision++;
  }

  // ---- one translation of the document, from start to stop ----
  function begin() {
    const rows = new Map(), visible = new Set(), queue = new Set(), pruned = new WeakSet();
    const scans = [], limits = {items:8,characters:1600,parallel:1,...options.limits};
    let alive = true, language = null, ready = false, sample = "", spare = "";
    let active = 0, waiting = 0, finished = 0, picking = false, scanning = false;
    let intersection, mutations, flushTimer, styleTimer, reportTimer;

    function report() {
      reportTimer ??= setTimeout(()=>{
        reportTimer = null;
        if (!alive) return;
        let failed = 0;
        for (const row of rows.values()) if (row.failed) failed++;
        notify({language,pending:queue.size + waiting,failed,done:finished});
      },150);
    }

    // ---- finding passages ----
    function claim(block,data) {
      if (rows.has(block)) return;
      if (!block.matches(prose)) {
        // Generic containers qualify as leaf prose in the reading area, or when they
        // hold a sentence of their own. A collection of cards or labels does not.
        const leaf = !block.querySelector(nested);
        if (!(leaf && block.closest(readingRoots + "," + prose)) && !sentence(leaf ? block.textContent : data)) return;
      }
      rows.set(block,{revision:0,done:false,busy:false,failed:false,stale:false,tries:0,edits:[],extra:null,applied:null});
      intersection.observe(block);
      if (!ready && sample.length < 4000) { if (data.length >= 24) sample += data + "\n"; else if (spare.length < 2000) spare += data + "\n"; }
    }
    function* walk(root) {
      if (!(root instanceof Element) || !root.isConnected) return;
      if (root.matches(protectedNodes)) pruned.add(root);
      if (root.closest(protectedNodes)) return;
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
        acceptNode(node) {
          if (node.nodeType === Node.TEXT_NODE) return NodeFilter.FILTER_ACCEPT;
          if (!node.matches(protectedNodes)) return NodeFilter.FILTER_SKIP;
          pruned.add(node);
          return NodeFilter.FILTER_REJECT;
        }
      });
      let parent = null, owner = null;
      while (walker.nextNode()) {
        const node = walker.currentNode;
        if (/\p{L}/u.test(node.data)) {
          if (node.parentElement !== parent) { parent = node.parentElement; owner = parent.closest(blocks); }
          if (owner) claim(owner,node.data.trim());
        }
        yield;
      }
    }
    function scan(root) { scans.push(walk(root)); if (!scanning) { scanning = true; slice(performance.now() + 12); } }
    function slice(deadline) {
      if (!alive) return;
      let steps = 0;
      while (scans.length) {
        if (scans[0].next().done) scans.shift();
        if ((++steps & 31) === 0 && performance.now() > deadline) break;
      }
      if (!ready && (sample.length >= 4000 || !scans.length)) void settle();
      if (!scans.length) { scanning = false; return; }
      if (document.hidden) setTimeout(()=>slice(performance.now() + 8),50);
      else requestIdleCallback(idle=>slice(performance.now() + Math.max(4,Math.min(idle.timeRemaining(),12))),{timeout:80});
    }
    let settling = false;
    async function settle() {
      if (settling) return;
      settling = true;
      const found = await pageLanguage(sample.length >= 200 ? sample : sample + spare,document.documentElement.lang);
      if (!alive) return;
      // A page that is still empty gets another look when its text arrives.
      if (!found && !rows.size) { settling = false; return; }
      language = found; ready = true;
      report(); void pump();
    }

    // ---- translating them ----
    function schedule(block) {
      const row = rows.get(block);
      if (row && !row.done && !row.busy && visible.has(block)) queue.add(block);
      void pump();
    }
    function ordered() {
      const tops = [];
      for (const block of queue) {
        const {top,bottom} = block.getBoundingClientRect();
        tops.push([bottom < 0 ? 2e6 - bottom : top > innerHeight ? 1e6 + top : top,block]);
        if (tops.length >= 256) break;
      }
      return tops.sort((a,b)=>a[0]-b[0]).map(row=>row[1]);
    }
    async function pick() {
      const jobs = [];
      let characters = 0;
      // The first request is small so the first lines appear quickly.
      const items = finished ? limits.items : Math.min(4,limits.items);
      for (const block of ordered()) {
        const row = rows.get(block);
        if (!row || row.done || row.busy || !visible.has(block) || block.closest(protectedNodes)) { queue.delete(block); continue; }
        // A passage from a failed request goes alone, so it cannot hold others back.
        if (row.tries && jobs.length) continue;
        queue.delete(block);
        const revision = row.revision, p = passage(block);
        if (!readable(p)) continue;
        const wanted = await needs(p.text,{page:language,lang:declared(block),target:options.language,known:options.known});
        if (!alive) return [];
        if (rows.get(block) !== row || row.revision !== revision) { schedule(block); continue; }
        // Style changes during the request compare against this, and leave it running.
        row.applied = signature(p);
        if (!wanted) { row.done = true; continue; }
        row.busy = true;
        let prefix = "{";
        while (p.literals.length && p.text.includes(prefix)) prefix += "{";
        const markers = p.literals.map((_,i)=>prefix + (i+1) + "}");
        const source = p.fragments.map((part,i)=>part + (markers[i] || "")).join("").trim();
        jobs.push({block,row,revision,...p,markers,source,originals:p.nodes.map(n=>n.nodeType === 3 ? n.data : n.textContent)});
        characters += source.length;
        if (row.tries || jobs.length >= items || characters >= limits.characters) break;
      }
      return jobs;
    }
    function declared(block) {
      const holder = block.closest("[lang]");
      return holder && holder !== document.documentElement ? normalize(holder.lang) : null;
    }
    const current = job => alive && rows.get(job.block) === job.row && job.row.revision === job.revision && job.block.isConnected
      && job.nodes.every((node,i)=>(node.nodeType === 3 ? node.data : node.textContent) === job.originals[i] && job.block.contains(node));
    async function pump() {
      if (picking || !ready) return;
      picking = true;
      try {
        while (alive && active < limits.parallel && queue.size && !document.hidden) {
          const jobs = await pick();
          if (!alive || !jobs.length) break;
          active++; waiting += jobs.length; report();
          void translate(jobs).finally(()=>{ active--; waiting -= jobs.length; report(); void pump(); });
        }
      } finally { picking = false; report(); }
    }
    /** Results in order, or null once nobody needs them. */
    async function ask(texts,jobs) {
      const pieces = texts.map(text=>split(text));
      const missing = [...new Set(pieces.flat())].filter(text=>!memory.has(text));
      while (missing.length) {
        if (document.hidden || !jobs.some(job=>current(job) && visible.has(job.block))) return null;
        const group = [];
        let size = 0;
        while (missing.length && group.length < limits.items && (!group.length || size + missing[0].length <= limits.characters)) {
          size += missing[0].length; group.push(missing.shift());
        }
        const key = memoryKey, reply = await request(group);
        if (!alive || key !== memoryKey) return null;
        if (!Array.isArray(reply) || reply.length !== group.length) throw new Error("Translation failed");
        group.forEach((text,i)=>remember(text,reply[i]));
      }
      const joint = /^(zh|ja|th)/.test(options.language || "") ? "" : " ";
      return pieces.map(parts=>parts.map(text=>memory.get(text)).join(joint).trim());
    }
    async function translate(jobs) {
      const again = job => { if (rows.get(job.block) === job.row && job.row.revision === job.revision) job.row.busy = false; schedule(job.block); };
      try {
        const values = await ask(jobs.map(job=>job.source),jobs);
        if (!values) { jobs.forEach(again); return; }
        const placed = [];
        for (const [i,job] of jobs.entries()) {
          if (!current(job)) { again(job); continue; }
          const value = values[i];
          let parts = null;
          if (value && value !== job.source) {
            parts = restoreLiterals(value,job.markers,job.literals);
            if (!parts) {
              // Some engines discard or duplicate placeholders. Translate only
              // the surrounding prose in that case and interleave local literals.
              const wanted = job.fragments.filter(text=>/[\p{L}\p{N}]/u.test(text)), found = await ask(wanted,[job]);
              if (!found || !current(job)) { again(job); continue; }
              parts = [];
              for (const [n,fragment] of job.fragments.entries()) {
                parts.push(wanted[0] === fragment && wanted.shift() !== undefined ? fragment.replace(fragment.trim(),()=>found.shift()) : fragment);
                if (n < job.literals.length) parts.push(job.literals[n]);
              }
            }
          }
          placed.push({job,value,parts});
        }
        // A link or emphasis can divide a single sentence into several text nodes.
        // Such a sentence keeps the site's own markup, with the translation below it.
        for (const item of placed) {
          const {job} = item;
          item.keep = mode === "bilingual" || job.nodes.length > 1 || job.literals.length > 0;
          if (item.parts && item.keep && current(job)) item.place = placement(job.block,job.nodes);
        }
        for (const {job,value,parts,keep,place} of placed) {
          if (!current(job)) { again(job); continue; }
          const {row,block} = job;
          if (place) { row.extra = annotation(parts); place(row.extra); }
          else if (parts && !keep) {
            const node = job.nodes[0], before = job.originals[0], applied = before.replace(before.trim(),()=>value);
            row.edits.push({node,before,applied}); node.data = applied;
          }
          row.done = true; row.busy = row.failed = false; finished++;
          if (row.edits.length) row.applied = signature(passage(block));
        }
      } catch {
        if (!alive) return;
        for (const job of jobs) {
          if (rows.get(job.block) !== job.row || job.row.revision !== job.revision) continue;
          job.row.busy = false;
          if (++job.row.tries < 3) setTimeout(()=>alive && schedule(job.block),job.row.tries*1200);
          else { job.row.done = job.row.failed = true; }
        }
      }
    }

    // ---- following the site's changes ----
    function drop(block,row) { restore(row); rows.delete(block); visible.delete(block); queue.delete(block); intersection.unobserve(block); }
    function check(block) {
      const row = rows.get(block);
      if (!row) return;
      if (!block.isConnected || !block.matches(blocks) || block.closest(protectedNodes)) { drop(block,row); return; }
      if (!visible.has(block)) { row.stale = true; return; }
      row.stale = false;
      if (row.applied !== null && (!row.extra || row.extra.isConnected) && signature(passage(block)) === row.applied) {
        if (!row.done && !row.tries) schedule(block);
        return;
      }
      restore(row);
      schedule(block);
    }
    const dirty = new Set(), restyled = new Set(), arrived = new Set();
    let removed = false;
    function flush() {
      flushTimer = null;
      if (!alive) return;
      if (removed) for (const [block,row] of rows) if (!block.isConnected) drop(block,row);
      removed = false;
      const added = [...arrived], changed = [...dirty];
      arrived.clear(); dirty.clear();
      for (const node of added) scan(node);
      for (const block of changed) check(block);
      if (added.length && !ready && !scanning) void settle();
      report();
    }
    function flushStyles() {
      styleTimer = null;
      if (!alive) return;
      const changed = [...restyled];
      restyled.clear();
      // Off-screen passages are checked when they come near. Animated pages stay cheap.
      for (const block of [...visible]) if (changed.length > 40 || changed.some(node=>node.contains(block) || block.contains(node))) check(block);
      report();
    }
    function observe(changes) {
      for (const c of changes) {
        const parent = c.target.nodeType === Node.TEXT_NODE ? c.target.parentElement : c.target;
        if (!(parent instanceof Element) || parent.closest("[data-patter-owned]")) continue;
        if (c.type === "attributes") {
          if (parent.matches(protectedNodes)) {
            if (!pruned.has(parent)) { pruned.add(parent); for (const block of rows.keys()) if (parent.contains(block)) dirty.add(block); }
          } else if (pruned.has(parent)) { pruned.delete(parent); arrived.add(parent); }
          const owner = parent.closest(blocks);
          if (c.attributeName !== "class" && c.attributeName !== "style") { if (owner) dirty.add(owner); }
          if (visible.size) restyled.add(parent);
          continue;
        }
        const block = parent.closest(blocks);
        if (c.type === "characterData") {
          if (parent.closest(excluded)) continue;
          const row = rows.get(block);
          if (!row) arrived.add(parent);
          else if (!row.edits.some(e=>e.node === c.target && e.applied === e.node.data)) dirty.add(block);
          continue;
        }
        const nodes = [...c.addedNodes,...c.removedNodes];
        if (nodes.length && nodes.every(n=>n.nodeType === 1 && n.hasAttribute("data-patter-owned"))) {
          // The site removed our annotation, for example by rendering the block again.
          if (c.removedNodes.length && rows.get(block)?.extra && !rows.get(block).extra.isConnected) dirty.add(block);
          continue;
        }
        if (c.removedNodes.length) removed = true;
        if (parent.closest(excluded)) continue;
        for (const n of c.addedNodes) { if (n.nodeType === 1) arrived.add(n); else if (n.nodeType === 3 && !rows.has(block)) arrived.add(parent); }
        if (rows.has(block)) dirty.add(block);
      }
      if (dirty.size || arrived.size || removed) flushTimer ??= setTimeout(flush,60);
      if (restyled.size) styleTimer ??= setTimeout(flushStyles,200);
    }
    const resume = () => { if (!document.hidden) for (const block of visible) schedule(block); };

    intersection = new IntersectionObserver(entries=>{
      for (const {target,isIntersecting} of entries) {
        if (!isIntersecting) { visible.delete(target); queue.delete(target); continue; }
        visible.add(target);
        const row = rows.get(target);
        if (row?.stale) check(target); else if (row && !row.done && !row.busy) queue.add(target);
      }
      report(); void pump();
    },{rootMargin:"20% 0px 50% 0px"});
    document.adoptedStyleSheets.push(layoutSheet);
    scan(document.body || document.documentElement);
    mutations = new MutationObserver(observe);
    mutations.observe(document.documentElement,{childList:true,characterData:true,subtree:true,attributes:true,
      attributeFilter:["translate","hidden","contenteditable","aria-hidden","role","inert","open","class","style"]});
    document.addEventListener("visibilitychange",resume);

    return {
      stop() {
        alive = false;
        intersection.disconnect(); mutations.disconnect(); document.removeEventListener("visibilitychange",resume);
        clearTimeout(flushTimer); clearTimeout(styleTimer); clearTimeout(reportTimer);
        for (const row of rows.values()) restore(row);
        const index = document.adoptedStyleSheets.indexOf(layoutSheet);
        if (index >= 0) document.adoptedStyleSheets.splice(index,1);
      },
      retry() { for (const [block,row] of rows) if (row.failed) { restore(row); schedule(block); } report(); },
      restyle() {
        for (const row of rows.values()) if (row.extra) {
          const next = annotation([]), flex = row.extra.style.getPropertyValue("flex"), column = row.extra.style.getPropertyValue("grid-column");
          row.extra.style.cssText = next.style.cssText;
          if (flex) row.extra.style.setProperty("flex",flex,"important");
          if (column) row.extra.style.setProperty("grid-column",column,"important");
        }
      }
    };
  }
  function remember(text,value) {
    if (typeof value !== "string" || !value.trim()) throw new Error("Translation failed");
    memory.set(text,value);
    if (memory.size > 4000) memory.delete(memory.keys().next().value);
  }
  globalThis.patterReader = {
    /** `next` is {language, look, known, limits}; `send` translates an array of texts; `changed` hears progress. */
    start(display,next,send,changed) {
      run?.stop(); run = null;
      mode = display; options = next; request = send; notify = changed;
      if (memoryKey !== next.language) { memory.clear(); memoryKey = next.language; }
      run = begin();
    },
    stop() { run?.stop(); run = null; mode = "original"; memory.clear(); memoryKey = ""; },
    look(name) { options.look = name; run?.restyle(); },
    retry() { run?.retry(); }
  };
})();
