// The analysis AudioContext resamples and downmixes to 16 kHz mono.
class Segmenter extends AudioWorkletProcessor {
  constructor() {
    super();
    this.data = new Int16Array(80000);
    this.pre = new Int16Array(2560);
    this.active = false; this.pos = 0; this.cursor = 0; this.preLen = 0; this.voiced = 0; this.quiet = 0;
  }
  process(inputs) {
    const frame = inputs[0]?.[0];
    if (!frame?.length) return true;
    let energy = 0;
    for (const v of frame) energy += v*v;
    const voice = energy/frame.length >= 0.000015;
    if (voice && !this.active) {
      if (this.preLen === this.pre.length) {
        this.data.set(this.pre.subarray(this.cursor));
        this.data.set(this.pre.subarray(0,this.cursor),this.pre.length-this.cursor);
      } else if (this.preLen > 0) {
        const start = (this.cursor - this.preLen + this.pre.length) % this.pre.length;
        if (start + this.preLen <= this.pre.length) {
          this.data.set(this.pre.subarray(start, start + this.preLen));
        } else {
          const tail = this.pre.length - start;
          this.data.set(this.pre.subarray(start));
          this.data.set(this.pre.subarray(0, this.preLen - tail), tail);
        }
      }
      this.active = true;
      this.pos = this.preLen;
    }
    if (voice) { this.voiced += frame.length; this.quiet=0; }
    else if (this.active) this.quiet += frame.length;
    for (const v of frame) {
      const x = Math.max(-32768,Math.min(32767,Math.round(v*32768)));
      this.pre[this.cursor]=x; this.cursor=(this.cursor+1)%this.pre.length;
      if (this.preLen < this.pre.length) this.preLen++;
      if (this.active && this.pos<this.data.length) this.data[this.pos++]=x;
    }
    if (this.active && (this.pos>=this.data.length-frame.length || this.quiet>= (this.pos>32000 ? 3200 : 5600))) {
      if (this.voiced>=768) {
        const buffer=this.data.slice(0,this.pos).buffer;
        this.port.postMessage({buffer,endFrame:currentFrame + frame.length},[buffer]);
      }
      this.active=false; this.pos=0; this.voiced=0; this.quiet=0; this.preLen=0;
    }
    // Outputs remain silent. The unaltered stream plays via the separate output context.
    return true;
  }
}
registerProcessor("patter-segmenter",Segmenter);
