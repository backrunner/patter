(() => {
  if (globalThis.patterDocument) return;
  globalThis.patterDocument = true;
  const prose = "p,h1,h2,h3,h4,h5,h6,li,blockquote,figcaption,caption,td,th,dt,dd,[role=paragraph],[role=heading]";
  const readingRoots = "main,article,section,[role=main],[role=article]";
  const blocks = `${prose},${readingRoots},:is(${readingRoots},${prose}) div`;
  const literalTags = "code,kbd,samp";
  const excluded = [
    "nav,form,input,textarea,select,button,label,summary,pre,script,style,noscript,svg,math,canvas,video,audio",
    "body > header :is(ol,ul),[role=banner] :is(ol,ul),.breadcrumb,.breadcrumbs,[itemtype$='/BreadcrumbList']",
    "[contenteditable]:not([contenteditable=false i]),[translate=no i],.notranslate,.sr-only,.visually-hidden,[inert],[hidden],[aria-hidden=true i]",
    "details:not([open]),[role=navigation],[role=menu],[role=menubar],[role=menuitem],[role=toolbar],[role=tablist]",
    "[role=button],[role=textbox],[role=combobox],[role=listbox],[role=slider],[role=switch],[role=checkbox],[role=radio],[role=search],[role=status],[role=alert],[data-patter-owned]"
  ].join(",");
  const protectedNodes = excluded + "," + literalTags;
  let session, life, watch, targetLanguage, mode="original", version=0, intersection, mutations, draining=false;
  let panel, captionText, captionOriginal, tracking, cue, cueTrack, cueVideo, lastLine;
  const rows = new Map(), visible = new Set(), queue = new Set();
  // Only rows containing our annotation change layout. Removing it restores
  // the site's cascade, including any styles it changed during translation.
  const layoutSheet = new CSSStyleSheet();
  layoutSheet.replaceSync(`
    :has(> [data-patter-owned="translation"][data-patter-row]) { flex-wrap: wrap !important; }
    :has(> [data-patter-owned="translation"][data-patter-clamp]) { -webkit-line-clamp: unset !important; }
  `);
  const msg = (action,extra={}) => chrome.runtime.sendMessage({to:"background",session,action,...extra});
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
    return {nodes, fragments, literals};
  }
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
  function topChild(block, node) {
    while (node.parentNode !== block) node = node.parentNode;
    return node;
  }
  function insertTranslation(block, nodes, note) {
    const tail = topChild(block, nodes[nodes.length - 1]);
    const style = getComputedStyle(block);
    if (style.webkitLineClamp !== "none") note.dataset.patterClamp = "";
    if (/flex|grid/.test(style.display)) {
      if (tail instanceof HTMLElement && !tail.matches("a") && nodes.every(node => tail.contains(node))
          && !/flex|grid/.test(getComputedStyle(tail).display) && !note.hasAttribute("data-patter-clamp")) {
        tail.append(note);
        return;
      }
      if (style.display.includes("grid")) note.style.setProperty("grid-column","1 / -1","important");
      else if (style.flexDirection.startsWith("row")) {
        note.dataset.patterRow = "";
        note.style.setProperty("flex","0 0 100%","important");
      }
    }
    // Keep a parent's translation with its text, above any nested list or table.
    tail.after(note);
  }
  function restore(row) {
    row.extra?.remove(); row.extra=null;
    for (const change of row.edits) if (change.node.data===change.applied) change.node.data=change.before;
    row.edits=[]; row.done=false; row.revision++;
  }
  function schedule(block) {
    if (visible.has(block) && !rows.get(block)?.done) queue.add(block);
    if (!draining && !document.hidden) void drain();
  }
  function readableBlock(block) {
    // Generic containers qualify only as leaf prose, never as a collection of cards.
    return !block.closest(protectedNodes) && (block.matches(prose) ||
      !block.querySelector("div,main,article,section,ul,ol,table," + prose));
  }
  function observe(root) {
    if (!(root instanceof Element) || root.closest(protectedNodes)) return;
    for (const block of [...(root.matches(blocks) ? [root] : []), ...root.querySelectorAll(blocks)]) {
      if (rows.has(block) || !readableBlock(block)) continue;
      rows.set(block,{revision:0,done:false,edits:[],extra:null});
      intersection.observe(block);
    }
  }
  async function render(block,row,rev,epoch) {
    const current=()=>session && version===epoch && rows.get(block)===row && row.revision===rev && block.isConnected && !block.closest(protectedNodes);
    const {nodes,fragments,literals}=passage(block);
    const proseText=fragments.join("");
    if (!nodes.length || !proseText.trim() || (literals.length && !/[\p{L}\p{N}]/u.test(proseText))) return;
    // A link or emphasis can divide a single sentence into several text nodes.
    // Translate that sentence together and retain the site's inline semantics.
    const keepOriginal=mode==="bilingual" || nodes.length>1 || literals.length>0;
    const originals=nodes.map(n=>n.data);
    async function translate(text) {
      const translated=[];
      let rest=text.trim();
      while (rest) {
        if (!current() || document.hidden || !visible.has(block)) return null;
        let end=Math.min(1100,rest.length);
        if (end<rest.length) {
          const space=rest.slice(0,end).search(/\s+\S*$/u);
          if (space>0) end=space;
          else if (/[\uD800-\uDBFF]/.test(rest[end-1])) end--;
        }
        const reply=await msg("translate",{text:rest.slice(0,end)});
        if (!current() || originals.some((v,i)=>nodes[i].data!==v || !block.contains(nodes[i]))) return null;
        if (reply?.error || typeof reply?.translation!=="string") throw new Error("Translation failed");
        translated.push(reply.translation);
        rest=rest.slice(end).trimStart();
      }
      return translated.join(" ").trim();
    }
    let prefix="{";
    while (literals.length && proseText.includes(prefix)) prefix+="{";
    const markers=literals.map((_,i)=>prefix + (i+1) + "}");
    const source=fragments.map((part,i)=>part + (markers[i] || "")).join("").trim();
    const value=await translate(source);
    if (current() && value && value!==source) {
      if (keepOriginal) {
        const note=document.createElement("span"); note.dataset.patterOwned="translation";
        note.style.cssText=`
          all: unset !important; display: block !important; margin-block-start: .2em !important;
          max-inline-size: 100% !important; white-space: normal !important; overflow-wrap: anywhere !important;
          text-transform: none !important; text-align: start !important; unicode-bidi: isolate !important;
        `;
        if (targetLanguage) note.lang=targetLanguage;
        note.dir="auto";
        let parts=restoreLiterals(value,markers,literals);
        if (!parts) {
          // Some engines discard or duplicate placeholders. Translate only
          // the surrounding prose in that case and interleave local literals.
          parts=[];
          for (const [i,fragment] of fragments.entries()) {
            let text=fragment;
            if (/[\p{L}\p{N}]/u.test(text)) {
              const translated=await translate(text);
              if (translated===null) return;
              text=text.replace(text.trim(),()=>translated);
            }
            parts.push(text);
            if (i<literals.length) parts.push(literals[i]);
          }
        }
        if (!current()) return;
        for (const part of parts) {
          if (typeof part==="string") note.append(part);
          else {
            const literal=document.createElement(part.node.localName);
            literal.textContent=part.text;
            note.append(literal);
          }
        }
        row.extra=note; insertTranslation(block,nodes,note);
      } else {
        const node=nodes[0], before=originals[0], applied=before.replace(before.trim(),()=>value);
        row.edits.push({node,before,applied}); node.data=applied;
      }
    }
    if (current()) row.done=true;
  }
  async function drain() {
    if (draining) return;
    draining=true;
    try {
      while (queue.size && !document.hidden && session) {
        const block=queue.values().next().value;
        queue.delete(block);
        const row=rows.get(block);
        if (!row || row.done || !visible.has(block)) continue;
        try { await render(block,row,row.revision,version); }
        catch { if (rows.get(block)===row && !queue.has(block)) row.done=true; }
      }
    } finally { draining=false; }
  }
  function stopPage() {
    version++; mode="original"; intersection?.disconnect(); mutations?.disconnect();
    document.removeEventListener("visibilitychange",resume);
    queue.clear(); visible.clear();
    for (const row of rows.values()) restore(row);
    rows.clear();
    const index = document.adoptedStyleSheets.indexOf(layoutSheet);
    if (index >= 0) document.adoptedStyleSheets.splice(index,1);
  }
  function resume() { if (!document.hidden) for (const block of visible) schedule(block); }
  function setPage(next) {
    stopPage(); mode=next;
    if (next==="original") return;
    document.adoptedStyleSheets.push(layoutSheet);
    intersection=new IntersectionObserver(entries=>{
      for (const {target,isIntersecting} of entries) {
        if (isIntersecting) { visible.add(target); schedule(target); }
        else { visible.delete(target); queue.delete(target); }
      }
    },{rootMargin:"100px"});
    observe(document.documentElement);
    mutations=new MutationObserver(changes=>{
      const dirty=new Set();
      let removed=false;
      for (const c of changes) {
        const parent=c.target.nodeType===Node.TEXT_NODE ? c.target.parentElement : c.target;
        if (!parent || parent.closest("[data-patter-owned]")) continue;
        if (c.type==="attributes") {
          if (rows.has(parent)) dirty.add(parent);
          const owner=parent.closest(blocks);
          if (owner) dirty.add(owner);
          for (const block of parent.querySelectorAll(blocks)) if (rows.has(block)) dirty.add(block);
          observe(parent);
        }
        if (parent.closest(excluded)) continue;
        const block=parent.closest(blocks);
        if (c.type==="characterData" && rows.get(block)?.edits.some(e=>e.node===c.target && e.applied===e.node.data)) continue;
        if (c.type==="childList") {
          const items=[...c.addedNodes,...c.removedNodes];
          if (items.length && items.every(n=>n.nodeType===1 && n.hasAttribute("data-patter-owned"))) continue;
          if (c.removedNodes.length) removed=true;
          for (const n of c.addedNodes) observe(n);
        }
        if (block) dirty.add(block);
      }
      if (removed) for (const [b,row] of rows) if (!b.isConnected || !b.matches(blocks) || b.closest(protectedNodes)) {
        restore(row); rows.delete(b); visible.delete(b); queue.delete(b); intersection.unobserve(b);
      }
      for (const b of dirty) {
        const row=rows.get(b);
        if (!row) {
          if (readableBlock(b)) observe(b);
          continue;
        }
        restore(row);
        if (!b.matches(blocks) || !readableBlock(b)) { rows.delete(b); visible.delete(b); queue.delete(b); intersection.unobserve(b); }
        else schedule(b);
      }
    });
    mutations.observe(document.documentElement,{childList:true,characterData:true,subtree:true,attributes:true,
      attributeFilter:["translate","hidden","contenteditable","aria-hidden","role","inert","open","class","style"]});
    document.addEventListener("visibilitychange",resume);
  }
  function clearCue() {
    if (cue && cueTrack) { try { cueTrack.removeCue(cue); } catch {} }
    if (cueTrack && cueTrack.mode!=="disabled") cueTrack.mode="disabled";
    cue=null; cueTrack=null; cueVideo=null;
  }
  const fullscreenTracks=new WeakMap();
  const trackedVideos=new Set();
  let playerCaptions=false, displayCaptions=true;
  function watchTracks(videos) {
    for (const video of trackedVideos) if (!videos.includes(video)) {
      for (const type of ["change","addtrack","removetrack"]) video.textTracks.removeEventListener(type,anchor);
      trackedVideos.delete(video);
    }
    for (const video of videos) if (!trackedVideos.has(video)) {
      for (const type of ["change","addtrack","removetrack"]) video.textTracks.addEventListener(type,anchor);
      trackedVideos.add(video);
    }
  }
  function anchor() {
    if (!panel) return;
    const fullscreen=document.fullscreenElement;
    const media=[...document.querySelectorAll("video,audio")];
    const playing=media.filter(v=>!v.paused && !v.ended && !v.muted && v.volume>0);
    // A paused video can still display a cue. An offscreen player, however,
    // should not hide the tab caption at the bottom of the visible page.
    const videos=(playing.length ? playing : media).filter(video=>{
      if (!(video instanceof HTMLVideoElement) || !video.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) return false;
      const rect=video.getBoundingClientRect();
      return rect.top<innerHeight && rect.left<innerWidth && rect.bottom>0 && rect.right>0;
    });
    if (fullscreen instanceof HTMLVideoElement && !videos.includes(fullscreen)) videos.push(fullscreen);
    watchTracks(videos);
    const showing=videos.some(video=>Array.from(video.textTracks).some(track=>track!==fullscreenTracks.get(video) &&
      (track.kind==="subtitles" || track.kind==="captions") && track.mode==="showing"));
    if (playerCaptions!==showing) {
      playerCaptions=showing;
      void msg("playerCaptions",{showing}).catch(()=>{});
    }
    if (!displayCaptions || showing) { clearCue(); panel.remove(); return; }
    const selected=playing.length===1 && videos.includes(playing[0]) ? playing[0] : null;
    if (fullscreen instanceof HTMLVideoElement) {
      if (lastLine && fullscreen===selected &&
          (cueVideo!==selected || !cue || cue.text!==lastLine || selected.currentTime<cue.startTime || selected.currentTime>=cue.endTime)) {
        clearCue(); cueVideo=selected;
        cueTrack=fullscreenTracks.get(selected) || selected.addTextTrack("captions","Patter");
        fullscreenTracks.set(selected,cueTrack); cueTrack.mode="showing";
        cue=new VTTCue(Math.max(0,selected.currentTime-.1),selected.currentTime+12,lastLine); cueTrack.addCue(cue);
      } else if (fullscreen!==cueVideo || (playing.length && fullscreen!==selected)) clearCue();
      panel.remove(); return;
    }
    clearCue(); panel.style.display="block";
    const root=fullscreen || document.documentElement;
    if (panel.parentNode!==root) root.append(panel);
    const rect=selected?.getBoundingClientRect();
    const left=rect ? Math.max(0,rect.left) : 0, right=rect ? Math.min(innerWidth,rect.right) : 0;
    const inView=rect && right-left>160 && Math.min(innerHeight,rect.bottom)-Math.max(0,rect.top)>100;
    panel.style.left=(inView ? (left+right)/2 : innerWidth/2)+"px";
    panel.style.bottom=(inView ? Math.max(12,innerHeight-Math.min(innerHeight,rect.bottom)+24) : 24)+"px";
    panel.style.maxWidth=Math.max(0,inView ? right-left-24 : innerWidth-32)+"px";
  }
  function captions(enabled) {
    clearInterval(tracking); clearCue(); panel?.remove(); panel=null; lastLine=null;
    watchTracks([]); playerCaptions=false; displayCaptions=true;
    document.removeEventListener("fullscreenchange",anchor);
    if (!enabled) return;
    panel=document.createElement("div"); panel.dataset.patterOwned="captions";
    panel.style.cssText="all:initial;position:fixed;width:max-content;transform:translateX(-50%);z-index:2147483647;pointer-events:none";
    const shadow=panel.attachShadow({mode:"closed"}), box=document.createElement("div");
    box.style.cssText="box-sizing:border-box;width:max-content;max-width:min(100%,640px);background:rgba(17,20,23,.92);color:white;font:600 19px/1.35 system-ui,sans-serif;text-align:center;border-radius:9px;padding:7px 14px;overflow-wrap:anywhere;white-space:pre-line";
    captionOriginal=document.createElement("div"); captionOriginal.style.cssText="font-size:.77em;font-weight:400;opacity:.86";
    captionText=document.createElement("div"); captionText.textContent=chrome.i18n.getMessage("waiting");
    box.setAttribute("role","status"); box.setAttribute("dir","auto"); box.append(captionOriginal,captionText); shadow.append(box);
    document.addEventListener("fullscreenchange",anchor);
    anchor(); tracking=setInterval(anchor,350);
  }
  function close() {
    const port=life; life=null; session=null;
    clearInterval(watch); stopPage(); captions(false);
    try { port?.disconnect(); } catch {}
  }
  chrome.runtime.onMessage.addListener((m,sender,respond)=>{
    if (m?.to!=="content" || sender.id!==chrome.runtime.id) return;
    if (m.action==="bind") {
      close(); session=m.session; targetLanguage=m.language;
      life=chrome.runtime.connect({name:"patter-document:"+session});
      life.onDisconnect.addListener(()=>{ if (session===m.session) close(); });
      watch=setInterval(()=>{ if (!chrome.runtime?.id) close(); },1000);
    } else if (m.session!==session) return;
    else if (m.action==="page") setPage(m.mode);
    else if (m.action==="captions") { captions(m.enabled); respond({playerCaptions}); return; }
    else if (m.action==="displayCaptions") { displayCaptions=m.enabled; anchor(); }
    else if (m.action==="close") close();
    else if (m.action==="line" && panel) {
      captionOriginal.textContent=m.translation && m.translation!==m.text ? m.text : "";
      captionText.textContent=m.translation || m.text;
      if (Array.isArray(m.turns) && m.turns.length) {
        const rows=m.turns.slice(-2).filter(t=>t.text);
        const label=t=>t.speakers.length ? chrome.i18n.getMessage("speaker")+" "+t.speakers.join("/")+" · " : "";
        if (rows.length) {
          captionOriginal.textContent=rows.length===1 && rows[0].translation ? rows[0].text : "";
          captionText.textContent=rows.map(t=>label(t)+(t.translation || t.text)).join("\n");
        }
      }
      lastLine=[captionOriginal.textContent,captionText.textContent].filter(Boolean).join("\n");
      anchor();
    }
    respond({});
  });
  addEventListener("pagehide",()=>{ if (session) { void msg("leaving").catch(()=>{}); close(); } });
})();
