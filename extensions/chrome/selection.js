// The bubble beside selected text. It is injected only when the user asks for a translation,
// in the frame that holds the selection.
(() => {
  if (globalThis.patterSelection) return;
  const text = key => chrome.i18n.getMessage(key);
  let host, shadow, actions, token = 0;

  /** The selection, with enough about its field to replace it safely later. */
  function activeControl() {
    let active = document.activeElement;
    while (active?.shadowRoot?.activeElement) active = active.shadowRoot.activeElement;
    return active;
  }
  function capture() {
    const active = activeControl();
    if (active instanceof HTMLTextAreaElement || active instanceof HTMLInputElement) {
      if (active.type === "password") return null;
      let start, end;
      // Fields such as email and number do not expose a selection.
      try { start = active.selectionStart; end = active.selectionEnd; } catch {}
      if (Number.isInteger(start) && end > start) {
        const value = active.value.slice(start,end);
        if (!value.trim()) return null;
        return {text:value,field:active,start,end,whole:active.value,editable:!active.readOnly && !active.disabled,rect:active.getBoundingClientRect()};
      }
    }
    const selection = getSelection();
    if (!selection?.rangeCount || selection.isCollapsed) return null;
    const range = selection.getRangeAt(0).cloneRange(), value = selection.toString();
    if (!value.trim()) return null;
    const holder = range.commonAncestorContainer.nodeType === 1 ? range.commonAncestorContainer : range.commonAncestorContainer.parentElement;
    const rects = range.getClientRects();
    return {text:value,range,editable:!!holder?.isContentEditable,root:holder?.isContentEditable ? holder : null,
      rect:rects.length ? rects[rects.length-1] : range.getBoundingClientRect()};
  }
  function replace(target,value) {
    if (!value.trim()) return false;
    // Spaces around the selection belong to the user's sentence, not to the translation.
    const [lead] = target.text.match(/^\s*/), [tail] = target.text.match(/\s*$/);
    const next = lead + value.trim() + (target.text.trim() ? tail : "");
    if (target.field) {
      const {field,start,end} = target;
      if (!field.isConnected || field.value !== target.whole || !target.editable || field.readOnly || field.disabled ||
          field.type === "password" || field.selectionStart !== start || field.selectionEnd !== end) return false;
      field.focus(); field.setSelectionRange(start,end);
      // Goes through the page's own editing, so undo and frameworks see it.
      if (document.execCommand("insertText",false,next) && field.value !== target.whole) return true;
      field.setRangeText(next,start,end,"end");
      field.dispatchEvent(new InputEvent("input",{bubbles:true,inputType:"insertReplacementText",data:next}));
      return true;
    }
    const selection = getSelection();
    if (!target.root?.isConnected || !target.root.isContentEditable || target.range.toString() !== target.plain ||
        !selection?.rangeCount || selection.getRangeAt(0).compareBoundaryPoints(Range.START_TO_START,target.range) !== 0 ||
        selection.getRangeAt(0).compareBoundaryPoints(Range.END_TO_END,target.range) !== 0) return false;
    target.root.closest("[contenteditable]")?.focus();
    selection.removeAllRanges(); selection.addRange(target.range);
    return document.execCommand("insertText",false,next);
  }

  function element(tag,name,content) {
    const node = document.createElement(tag);
    if (name) node.className = name;
    if (content) node.textContent = content;
    return node;
  }
  function close() {
    token++;
    actions?.abort(); actions = null;
    if (host && location.protocol === "chrome-extension:") window.close();
    host?.remove(); host = shadow = null;
    removeEventListener("keydown",onKey,true); removeEventListener("pointerdown",onPointer,true);
  }
  function onKey(event) { if (event.key === "Escape") { event.stopPropagation(); event.preventDefault(); close(); } }
  function onPointer(event) { if (!event.composedPath().includes(host)) close(); }
  function open(rect) {
    close();
    host = element("div"); host.dataset.patterOwned = "selection";
    host.style.cssText = "all:initial;position:absolute;left:0;top:0;z-index:2147483647;inline-size:max-content;color-scheme:light dark";
    shadow = host.attachShadow({mode:"closed"});
    const style = element("style");
    style.textContent = `
      :host { color-scheme: light dark; }
      .box { box-sizing: border-box; max-inline-size: min(420px,calc(100vw - 24px)); min-inline-size: 200px; padding: 12px 16px 10px; border-radius: 18px;
        font: 15px/1.5 system-ui, sans-serif; color: light-dark(rgba(0,0,0,.86),rgba(255,255,255,.92)); background: light-dark(rgba(248,248,248,.76),rgba(40,40,40,.72));
        -webkit-backdrop-filter: blur(24px) saturate(1.8); backdrop-filter: blur(24px) saturate(1.8);
        border: 1px solid light-dark(rgba(0,0,0,.1),rgba(255,255,255,.18));
        box-shadow: inset 0 1px 0 light-dark(rgba(255,255,255,.85),rgba(255,255,255,.12)), 0 10px 32px rgba(0,0,0,.2), 0 1px 3px rgba(0,0,0,.12); }
      .value { white-space: pre-wrap; overflow-wrap: anywhere; max-block-size: 40vh; overflow-y: auto; }
      .value.quiet { opacity: .74; }
      .foot { display: flex; flex-wrap: wrap; justify-content: end; align-items: center; gap: 6px; margin-block-start: 8px; margin-inline-end: -6px; font-size: 12px; }
      .foot:not(:has(button)) .note:empty { display: none; }
      .note { flex: 1; opacity: .8; padding-inline-end: 8px; overflow-wrap: anywhere; }
      button { font: inherit; font-weight: 600; color: light-dark(#181818,#fff); background: light-dark(#fff,#252525); border: 1px solid light-dark(#bbb,#777); border-radius: 14px; min-block-size: 28px; padding: 0 11px; cursor: default; white-space: nowrap; }
      button:hover { background: light-dark(rgba(0,0,0,.12),rgba(255,255,255,.2)); }
      button.main { color: #fff; background: light-dark(#066e57,#138568); border-color: transparent; }
      button.main:hover { filter: brightness(1.12); }
      button:focus-visible { outline: 2px solid light-dark(#066e57,#138568); }
      @media (prefers-reduced-transparency: reduce) { .box { background: light-dark(#fff,#2b2b2b); -webkit-backdrop-filter: none; backdrop-filter: none; } }`;
    const box = element("div","box"), value = element("div","value quiet",text("translating")), foot = element("div","foot");
    box.setAttribute("role","status"); value.dir = "auto";
    foot.append(element("span","note"));
    box.append(value,foot); shadow.append(style,box);
    document.documentElement.append(host);
    place(rect);
    addEventListener("keydown",onKey,true); addEventListener("pointerdown",onPointer,true);
    return {value,foot,note:foot.firstChild};
  }
  function place(rect) {
    const {width,height} = host.getBoundingClientRect(), gap = 8;
    const left = Math.min(Math.max(12,rect.left),Math.max(12,document.documentElement.clientWidth - width - 12));
    const below = rect.bottom + gap + height <= innerHeight || rect.top < height + gap;
    const top = Math.min(Math.max(12,below ? rect.bottom + gap : rect.top - gap - height),Math.max(12,innerHeight - height - 12));
    // Relative to the containing block, whatever margins or positioning the site gives its root.
    const origin = host.getBoundingClientRect();
    host.style.left = (parseFloat(host.style.left) || 0) + left - origin.left + "px";
    host.style.top = (parseFloat(host.style.top) || 0) + top - origin.top + "px";
  }
  const centre = () => ({left:innerWidth/2 - 150,right:innerWidth/2 + 150,top:innerHeight/3,bottom:innerHeight/3});

  /** `rewrite` puts the result straight into the field. `fallback` is text from a frame we cannot enter. */
  async function translate({rewrite=false,fallback="",fallbackOnly=false,imageURL,visible}={}) {
    const image = visible || (imageURL && Array.from(document.images).find(im=>im.currentSrc === imageURL || im.src === imageURL));
    const blocked = !fallbackOnly && activeControl()?.type === "password";
    const found = imageURL ? {rect:image?.getBoundingClientRect() || centre()} : blocked ? null :
      (!fallbackOnly && capture()) || (fallback ? {text:fallback,rect:centre()} : null);
    if (found?.range) found.plain = found.range.toString();
    const view = open(found?.rect.width || found?.rect.height || found?.rect.top ? found.rect : centre()), own = token;
    const say = (message,quiet) => {
      if (own !== token) return;
      view.value.textContent = message; view.value.classList.toggle("quiet",!!quiet);
      place(found?.rect || centre());
    };
    if (!found) { say(text("selectText"),true); return {error:"empty"}; }
    if (rewrite && !found.editable) { say(text("notEditable"),true); return {error:"readonly"}; }
    let reply;
    try {
      if (imageURL) {
        let bytes;
        try {
          bytes = visible ? await visibleBytes(image,imageURL,own) : imageBytes(image);
        } catch {}
        if (own !== token) return {error:"closed"};
        if (!bytes) {
          if (!visible && image && window === top && image.naturalWidth) {
            const button = element("button","main",text("visibleImage"));
            button.addEventListener("click",event=>{
              if (event.isTrusted && own === token) void translate({imageURL,visible:image});
            });
            view.foot.append(button);
            say(text("imageCaptureHint"),true);
          } else say(text("imageUnavailable"),true);
          return {error:"unreadable"};
        }
        reply = await chrome.runtime.sendMessage({to:"background",action:"image",imageBase64:bytes});
      } else reply = await chrome.runtime.sendMessage({to:"background",action:"selection",text:found.text});
    }
    catch (e) { reply = {error:e.message}; }
    if (own !== token) return {error:"closed"};
    if (reply?.error || typeof reply?.translation !== "string") { say(reply?.error || text("disconnected"),true); return {error:reply?.error}; }
    if (rewrite) {
      if (replace(found,reply.translation)) { close(); return {translation:reply.translation,replaced:true}; }
      say(text("fieldChanged") + "\n\n" + reply.translation);
    } else say(reply.translation);
    view.note.textContent = [reply.source && reply.source + " → " + reply.targetTitle,reply.engine].filter(Boolean).join(" · ");
    const copy = element("button","main",text("copy"));
    copy.addEventListener("mousedown",event=>event.preventDefault());
    copy.addEventListener("click",async()=>{
      try { await navigator.clipboard.writeText(reply.translation); copy.textContent = text("copied"); }
      catch {
        if (own !== token) return;
        const area = element("textarea");
        area.value = reply.translation; shadow.append(area); area.select();
        try { if (document.execCommand("copy")) copy.textContent = text("copied"); }
        finally { area.remove(); }
      }
    });
    view.foot.append(copy);
    if (found.editable && !rewrite) watchEditor(found,reply.translation,copy,view.foot);
    place(found.rect);
    return {translation:reply.translation};
  }

  // Only the original selection or a confirmed caret in the same editor can receive the result.
  function writeTarget(found) {
    if (found.field) {
      const {field} = found;
      if (activeControl() !== field || !field.isConnected || field.readOnly || field.disabled ||
          field.type === "password" || field.value !== found.whole) return;
      const start = field.selectionStart, end = field.selectionEnd;
      if (start === found.start && end === found.end) return found;
      if (Number.isInteger(start) && start === end) return {...found,start,end,text:""};
      return;
    }
    const editor = found.root?.closest("[contenteditable]");
    const selection = getSelection();
    if (!editor?.isContentEditable || activeControl() !== editor || !selection?.rangeCount) return;
    const range = selection.getRangeAt(0);
    if (!editor.contains(range.commonAncestorContainer)) return;
    if (range.collapsed) return {...found,root:editor,range:range.cloneRange(),plain:"",text:""};
    if (range.compareBoundaryPoints(Range.START_TO_START,found.range) === 0 &&
        range.compareBoundaryPoints(Range.END_TO_END,found.range) === 0 && range.toString() === found.plain) return found;
  }

  function watchEditor(found,translation,copy,foot) {
    actions = new AbortController();
    const button = element("button","main");
    let current;
    const refresh = ()=>{
      current = writeTarget(found);
      copy.classList.toggle("main",!current);
      if (current) {
        button.textContent = text(current === found ? "replaceSelection" : "insertTranslation");
        if (!button.isConnected) foot.append(button);
      } else button.remove();
      place(found.rect);
    };
    button.addEventListener("mousedown",event=>event.preventDefault());
    button.addEventListener("click",()=>{
      const live = writeTarget(found);
      if (live && (live === found) === (current === found) && replace(live,translation)) close();
      else refresh();
    });
    for (const event of ["selectionchange","input","focusin","focusout"]) {
      document.addEventListener(event,refresh,{capture:true,signal:actions.signal});
    }
    const attributes = new MutationObserver(refresh);
    attributes.observe(found.field || found.root.closest("[contenteditable]") || found.root,
      {attributeFilter:["readonly","disabled","type","contenteditable"]});
    actions.signal.addEventListener("abort",()=>attributes.disconnect());
    refresh();
  }
  // Hide the bubble and verify that the image is still visible and stationary
  // before handing any pixels to the OCR service.
  async function visibleBytes(image,url,own) {
    const panel = host;
    function bounds() {
      if (own !== token || !document.hasFocus() || document.hidden || !image.isConnected ||
          image.currentSrc !== url || visualViewport?.scale !== 1) return;
      const box = image.getBoundingClientRect();
      const l = Math.max(0,box.left), r = Math.min(document.documentElement.clientWidth,box.right);
      const t = Math.max(0,box.top), b = Math.min(document.documentElement.clientHeight,box.bottom);
      if (r-l < 8 || b-t < 8) return;
      for (const x of [l+2,(l+r)/2,r-2]) for (const y of [t+2,(t+b)/2,b-2]) {
        if (document.elementFromPoint(x,y) !== image) return;
      }
      return {left:l/innerWidth,right:r/innerWidth,top:t/innerHeight,bottom:b/innerHeight};
    }
    let blurred = false;
    const cancel = ()=>{ blurred = true; };
    addEventListener("blur",cancel);
    panel.style.visibility = "hidden";
    try {
      await new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve)));
      const rect = bounds();
      if (blurred || !rect) return;
      const data = await chrome.runtime.sendMessage({to:"background",action:"visibleImage",rect});
      if (!data?.startsWith("data:image/png;base64,")) return;
      const crop = new Image();
      crop.src = data;
      await crop.decode();
      if (!blurred && JSON.stringify(rect) === JSON.stringify(bounds())) return imageBytes(crop);
    } finally {
      removeEventListener("blur",cancel);
      panel.style.visibility = "";
    }
  }

  // Never fetch the image URL. Keep the native message within its frame limit.
  function imageBytes(image) {
    if (!image?.naturalWidth || !image.naturalHeight) return null;
    const canvas = document.createElement("canvas");
    const context = canvas.getContext("2d");
    let scale = Math.min(1,2560 / Math.max(image.naturalWidth,image.naturalHeight));
    for (let i = 0; i < 6; i++, scale *= .77) {
      canvas.width = Math.max(1,Math.round(image.naturalWidth * scale));
      canvas.height = Math.max(1,Math.round(image.naturalHeight * scale));
      context.fillStyle = "#fff";
      context.fillRect(0,0,canvas.width,canvas.height);
      context.drawImage(image,0,0,canvas.width,canvas.height);
      const encoded = canvas.toDataURL("image/jpeg",.9).split(",")[1];
      if (encoded?.length <= 240000) return encoded;
    }
    return null;
  }

  globalThis.patterSelection = {translate,close,holds:()=>!!capture(),text:()=>shadow?.querySelector(".box").textContent || ""};
})();
