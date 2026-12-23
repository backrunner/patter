(() => {
  if (globalThis.patterDocument) return;
  globalThis.patterDocument = true;
  let session, life, watch;
  let panel, captionText, captionOriginal, tracking, cue, cueTrack, cueVideo, lastLine;
  const msg = (action,extra={}) => chrome.runtime.sendMessage({to:"background",session,action,...extra});
  let reading = {};
  function setPage(mode) {
    if (mode==="original") { patterReader.stop(); return; }
    patterReader.start(mode,reading,async texts=>{
      const reply=await msg("translate",{texts});
      if (reply?.error) throw new Error(reply.error);
      return reply?.translations;
    },state=>{ if (session) void msg("reading",{state}).catch(()=>{}); });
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
    clearInterval(watch); patterReader.stop(); captions(false);
    try { port?.disconnect(); } catch {}
  }
  chrome.runtime.onMessage.addListener((m,sender,respond)=>{
    if (m?.to!=="content" || sender.id!==chrome.runtime.id) return;
    if (m.action==="bind") {
      close(); session=m.session; reading=m.reading || {};
      life=chrome.runtime.connect({name:"patter-document:"+session});
      life.onDisconnect.addListener(()=>{ if (session===m.session) close(); });
      watch=setInterval(()=>{ if (!chrome.runtime?.id) close(); },1000);
    } else if (m.session!==session) return;
    else if (m.action==="page") setPage(m.mode);
    else if (m.action==="look") { reading.look=m.look; patterReader.look(m.look); }
    else if (m.action==="retry") patterReader.retry();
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
          captionOriginal.textContent=rows.length===1 && rows[0].translation && rows[0].translation!==rows[0].text ? rows[0].text : "";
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
