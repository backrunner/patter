const tracks = new Map();
const controller = chrome.runtime.connect({name:"patter-audio"});
let connected = true;
controller.onDisconnect.addListener(() => {
  connected = false;
  for (const s of [...tracks.values()]) stop(s);
});
function report(s,action,fields={}) {
  chrome.runtime.sendMessage({to:"background",tab:s.tab,session:s.key,action,...fields}).catch(()=>{ stop(s); });
}
function stop(s) {
  if (tracks.get(s.tab) === s) tracks.delete(s.tab);
  s.stopped=true;
  for (const track of s.stream?.getTracks() || []) track.stop();
  for (const context of s.contexts) void context.close().catch(()=>{});
  if (s.node) s.node.port.onmessage=null;
}
async function start(m) {
  if (!connected) throw new Error(chrome.i18n.getMessage("disconnected"));
  const previous = tracks.get(m.tab); if (previous) stop(previous);
  const s = {tab:m.tab,key:m.session,contexts:[],stopped:false};
  tracks.set(s.tab,s);
  try {
    s.stream = await navigator.mediaDevices.getUserMedia({audio:{mandatory:{chromeMediaSource:"tab",chromeMediaSourceId:m.streamId}},video:false});
    if (s.stopped) { stop(s); return; }
    const output = new AudioContext();
    s.contexts.push(output);
    output.createMediaStreamSource(s.stream).connect(output.destination);
    const analysis = new AudioContext({sampleRate:16000});
    s.contexts.push(analysis);
    await analysis.audioWorklet.addModule("segmenter.js");
    if (s.stopped) return;
    s.node = new AudioWorkletNode(analysis,"patter-segmenter",{channelCount:1,channelCountMode:"explicit",outputChannelCount:[1]});
    analysis.createMediaStreamSource(s.stream).connect(s.node).connect(analysis.destination);
    s.node.port.onmessage = e => {
      if (s.stopped) return;
      const bytes = new Uint8Array(e.data.buffer);
      const clock = analysis.getOutputTimestamp();
      const endTimeMs = clock.performanceTime > 0
          ? Math.round(performance.timeOrigin + clock.performanceTime
              + (e.data.endFrame / analysis.sampleRate - clock.contextTime) * 1000)
          : Date.now();
      let packed = "";
      for (let i=0;i<bytes.length;i+=8192) packed += String.fromCharCode(...bytes.subarray(i,i+8192));
      report(s,"pcm",{pcm:btoa(packed),endTimeMs});
    };
    s.stream.getAudioTracks()[0].addEventListener("ended",()=>{ if (!s.stopped) { report(s,"ended"); stop(s); } },{once:true});
    await Promise.all([analysis.resume(),output.resume()]);
  } catch(e) { stop(s); throw e; }
}
chrome.runtime.onMessage.addListener((m,sender,respond) => {
  if (m?.to !== "offscreen" || sender.url !== chrome.runtime.getURL("background.js")) return;
  if (m.action === "start") {
    start(m).then(()=>respond({}),e=>respond({error:e.message}));
    return true;
  }
  if (m.action === "stop") {
    const s=tracks.get(m.tab);
    if (s?.key===m.session) stop(s);
    respond({});
  }
});

