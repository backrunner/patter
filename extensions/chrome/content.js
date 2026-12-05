(() => {
  if (globalThis.patterDocument) return;
  globalThis.patterDocument = true;
  const blocks = "p,h1,h2,h3,h4,h5,h6,li,blockquote,figcaption,td,th,dt,dd";
  const protectedNodes = "form,input,textarea,select,button,code,pre,kbd,script,style,noscript,[contenteditable]:not([contenteditable=false]),[role=textbox],[translate=no],[hidden],[aria-hidden=true],[data-patter-owned]";
  let session, life, watch, mode="original", version=0, intersection, mutations, draining=false;
  let panel, captionText, captionOriginal, tracking, cue, cueTrack, cueVideo, lastLine;
  const rows = new Map(), visible = new Set(), queue = new Set();
  const msg = (action,extra={}) => chrome.runtime.sendMessage({to:"background",session,action,...extra});
  function words(block) {
    const nodes=[];
    const walk=document.createTreeWalker(block, NodeFilter.SHOW_TEXT);
    while (walk.nextNode()) {
      const node=walk.currentNode, parent=node.parentElement;
      if (!parent || !node.data.trim() || parent.closest(protectedNodes) || parent.closest(blocks)!==block) continue;
      if (!parent.getClientRects().length || getComputedStyle(parent).visibility!=="visible") continue;
      nodes.push(node);
    }
    return nodes;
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
  function observe(root) {
    if (!(root instanceof Element)) return;
    for (const block of [...(root.matches(blocks) ? [root] : []), ...root.querySelectorAll(blocks)]) {
      if (rows.has(block) || block.closest(protectedNodes)) continue;
      rows.set(block,{revision:0,done:false,edits:[],extra:null});
      intersection.observe(block);
    }
  }
  async function render(block,row,rev,epoch) {
    const current=()=>session && version===epoch && rows.get(block)===row && row.revision===rev && block.isConnected;
    const nodes=words(block);
    if (!nodes.length) return;
    // A link or emphasis can divide a single sentence into several text nodes.
    // Translate that sentence together and retain the site's inline semantics.
    const keepOriginal=mode==="bilingual" || nodes.length>1;
    const originals=nodes.map(n=>n.data);
    const source=originals.join(" ").trim();
    const translated=[];
    // Bound individual requests even for pages with a single long paragraph.
    const parts=source.match(/[\s\S]{1,1100}(?:\s+|$)|[\s\S]{1,1100}/gu) || [];
    for (const part of parts) {
      if (!current() || document.hidden || !visible.has(block)) return;
      const reply=await msg("translate",{text:part});
      if (!current() || originals.some((v,i)=>nodes[i].data!==v)) return;
      if (reply?.error || typeof reply?.translation!=="string") throw new Error("Translation failed");
      translated.push(reply.translation);
    }
    const value=translated.join(" ").trim();
    if (current() && value && value!==source) {
      if (keepOriginal) {
        const note=document.createElement("span"); note.dataset.patterOwned="translation";
        note.style.cssText="display:block;margin-block-start:.25em;opacity:.85;font:inherit";
        note.dir="auto"; note.textContent=value; row.extra=note; block.append(note);
      } else {
        const node=nodes[0], before=originals[0], applied=before.replace(source,()=>value);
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
        catch { if (rows.get(block)===row) row.done=true; }
      }
    } finally { draining=false; }
  }
  function stopPage() {
    version++; mode="original"; intersection?.disconnect(); mutations?.disconnect();
    document.removeEventListener("visibilitychange",resume);
    queue.clear(); visible.clear();
    for (const row of rows.values()) restore(row);
    rows.clear();
  }
  function resume() { if (!document.hidden) for (const block of visible) schedule(block); }
  function setPage(next) {
    stopPage(); mode=next;
    if (next==="original") return;
    intersection=new IntersectionObserver(entries=>{
      for (const {target,isIntersecting} of entries) {
        if (isIntersecting) { visible.add(target); schedule(target); }
        else { visible.delete(target); queue.delete(target); }
      }
    },{rootMargin:"100px"});
    observe(document.documentElement);
    mutations=new MutationObserver(changes=>{
      const dirty=new Set();
      for (const c of changes) {
        const parent=c.target.nodeType===Node.TEXT_NODE ? c.target.parentElement : c.target;
        if (c.type==="attributes" && parent && !parent.closest("[data-patter-owned]")) {
          const owner=parent.closest(blocks);
          if (owner) dirty.add(owner);
          for (const block of parent.querySelectorAll(blocks)) if (rows.has(block)) dirty.add(block);
          observe(parent);
        }
        if (!parent || parent.closest(protectedNodes)) continue;
        const block=parent.closest(blocks);
        if (c.type==="characterData" && rows.get(block)?.edits.some(e=>e.node===c.target && e.applied===e.node.data)) continue;
        if (c.type==="childList") {
          const items=[...c.addedNodes,...c.removedNodes];
          if (items.length && items.every(n=>n.nodeType===1 && n.hasAttribute("data-patter-owned"))) continue;
          for (const n of c.addedNodes) observe(n);
        }
        if (block) dirty.add(block);
      }
      for (const [b,row] of rows) if (!b.isConnected) {
        restore(row); rows.delete(b); visible.delete(b); queue.delete(b); intersection.unobserve(b);
      }
      for (const b of dirty) if (rows.has(b)) {
        restore(rows.get(b));
        if (b.closest(protectedNodes)) { rows.delete(b); visible.delete(b); queue.delete(b); intersection.unobserve(b); }
        else schedule(b);
      }
    });
    mutations.observe(document.documentElement,{childList:true,characterData:true,subtree:true,attributes:true,
      attributeFilter:["translate","hidden","contenteditable","aria-hidden","role"]});
    document.addEventListener("visibilitychange",resume);
  }
  function clearCue() {
    if (cue && cueTrack) { try { cueTrack.removeCue(cue); } catch {} }
    if (cueTrack) cueTrack.mode="disabled";
    cue=null; cueTrack=null; cueVideo=null;
  }
  const fullscreenTracks=new WeakMap();
  function anchor() {
    if (!panel) return;
    const fullscreen=document.fullscreenElement;
    const media=[...document.querySelectorAll("video")].filter(v=>!v.paused && !v.ended && !v.muted && v.volume>0 && v.getClientRects().length);
    const selected=media.length===1 ? media[0] : null;
    if (fullscreen instanceof HTMLVideoElement && fullscreen===selected && lastLine) {
      if (cueVideo!==selected || cue?.text!==lastLine || selected.currentTime<cue.startTime || selected.currentTime>=cue.endTime) {
        clearCue(); cueVideo=selected;
        cueTrack=fullscreenTracks.get(selected) || selected.addTextTrack("captions","Patter");
        fullscreenTracks.set(selected,cueTrack); cueTrack.mode="showing";
        cue=new VTTCue(Math.max(0,selected.currentTime-.1),selected.currentTime+12,lastLine); cueTrack.addCue(cue);
      }
      panel.style.display="none"; return;
    }
    clearCue(); panel.style.display="block";
    const root=fullscreen || document.documentElement;
    if (panel.parentNode!==root) root.append(panel);
    const rect=selected?.getBoundingClientRect();
    const inView=rect && rect.width>160 && rect.height>100 && rect.bottom>40 && rect.top<innerHeight-40;
    panel.style.left=(inView ? Math.max(0,Math.min(innerWidth,rect.left+rect.width/2)) : innerWidth/2)+"px";
    panel.style.bottom=(inView ? Math.max(12,innerHeight-Math.min(innerHeight,rect.bottom)+24) : 24)+"px";
    panel.style.maxWidth=(inView ? Math.min(innerWidth-32,rect.width-24) : Math.max(150,innerWidth-48))+"px";
  }
  function captions(enabled) {
    clearInterval(tracking); clearCue(); panel?.remove(); panel=null; lastLine=null;
    if (!enabled) return;
    panel=document.createElement("div"); panel.dataset.patterOwned="captions";
    panel.style.cssText="all:initial;position:fixed;width:max-content;transform:translateX(-50%);z-index:2147483647;pointer-events:none";
    const shadow=panel.attachShadow({mode:"closed"}), box=document.createElement("div");
    box.style.cssText="box-sizing:border-box;width:max-content;max-width:min(100%,640px);background:rgba(17,20,23,.92);color:white;font:600 19px/1.35 system-ui,sans-serif;text-align:center;border-radius:9px;padding:7px 14px;overflow-wrap:anywhere;white-space:pre-line";
    captionOriginal=document.createElement("div"); captionOriginal.style.cssText="font-size:.77em;font-weight:400;opacity:.86";
    captionText=document.createElement("div"); captionText.textContent=chrome.i18n.getMessage("waiting");
    box.setAttribute("role","status"); box.setAttribute("dir","auto"); box.append(captionOriginal,captionText); shadow.append(box);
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
      close(); session=m.session;
      life=chrome.runtime.connect({name:"patter-document:"+session});
      life.onDisconnect.addListener(()=>{ if (session===m.session) close(); });
      watch=setInterval(()=>{ if (!chrome.runtime?.id) close(); },1000);
    } else if (m.session!==session) return;
    else if (m.action==="page") setPage(m.mode);
    else if (m.action==="captions") captions(m.enabled);
    else if (m.action==="close") close();
    else if (m.action==="line" && panel) {
      lastLine=m.translation ? m.text+"\n"+m.translation : m.text;
      captionOriginal.textContent=m.translation && m.translation!==m.text ? m.text : "";
      captionText.textContent=m.translation || m.text; anchor();
      if (Array.isArray(m.turns) && m.turns.length) {
        const rows=m.turns.slice(-2).filter(t=>t.text);
        const label=t=>t.speakers.length ? chrome.i18n.getMessage("speaker")+" "+t.speakers.join("/")+" · " : "";
        if (rows.length) {
          captionOriginal.textContent=rows.length===1 && rows[0].translation ? rows[0].text : "";
          captionText.textContent=rows.map(t=>label(t)+(t.translation || t.text)).join("\n");
          lastLine=captionText.textContent; anchor();
        }
      }
    }
    respond({});
  });
  addEventListener("pagehide",()=>{ if (session) { void msg("leaving").catch(()=>{}); close(); } });
})();
