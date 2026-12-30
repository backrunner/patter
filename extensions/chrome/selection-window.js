// For documents that allow Chrome to pass a selection but cannot host the bubble.
(async()=>{
  const id = location.hash.slice(1);
  const fallback = await chrome.runtime.sendMessage({to:"background",action:"detached",id});
  if (!fallback) { window.close(); return; }
  await globalThis.patterSelection.translate({fallback,fallbackOnly:true});
})();
