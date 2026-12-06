#!/usr/bin/env python3
"""Measure VAD on local instrumental, sung and speech recordings. No media is downloaded."""
from array import array
import argparse
import base64
import hashlib
import json
import math
from pathlib import Path
import subprocess
import sys

def default_asr() -> Path:
    root = Path.home() / "Library/Application Support/Patter/Models"
    sel = root / "selection.json"
    if sel.is_file():
        chosen = json.loads(sel.read_text()).get("asr")
        if chosen and (root / chosen).is_dir():
            return root / chosen
    for name in ("qwen3-asr-17b", "qwen3-asr-17b-8bit", "asr", "qwen3-asr-06b-8bit"):
        if (root / name).is_dir():
            return root / name
    return root / "asr"


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("worker", type=Path)
parser.add_argument("--asr", type=Path, default=default_asr())
parser.add_argument("--vad", required=True, type=Path)
parser.add_argument("--instrumental", required=True, type=Path)
parser.add_argument("--vocal", required=True, type=Path)
parser.add_argument("--speech", required=True, type=Path)
args = parser.parse_args()
rate = 16000


def frames(path, start, duration):
    command = ["ffmpeg","-v","error","-ss",str(start),"-i",str(path),"-t",str(duration),
               "-map","0:a:0","-ar",str(rate),"-ac","1","-f","s16le","pipe:1"]
    raw = subprocess.check_output(command)
    samples = array("h",raw)
    if sys.byteorder != "little":
        samples.byteswap()
    return samples


def rms(x):
    return math.sqrt(sum(v*v for v in x)/len(x))


def wire(x):
    result = array("h",x)
    if sys.byteorder != "little":
        result.byteswap()
    return base64.b64encode(result.tobytes()).decode()


clips = []
for category,path in (("instrumental",args.instrumental),("vocal",args.vocal)):
    for start in (5,17,29,41,53,65):
        data = frames(path,start,5)
        if len(data) == rate*5:
            clips.append((f"{category}:{start}s", data))
speech = frames(args.speech,0,8)
music = frames(args.instrumental,17,len(speech)/rate)
if not speech or len(music) != len(speech) or min(rms(speech),rms(music))<1:
    parser.error("Provide audible speech and a sufficiently long instrumental accompaniment.")
clips.append(("unmixedSpeech",speech))
for snr in (12,0,-8):
    gain=rms(speech)/rms(music)/10**(snr/20)
    mixture=[x+gain*y for x,y in zip(speech,music)]
    scale=min(1,32000/max(max(abs(v) for v in mixture),1))
    clips.append((f"speechOverMusic:{snr}dB",array("h",(round(v*scale) for v in mixture))))

rows={}
for mode, extra in (("gate",["--vad",str(args.vad)]),("ungated",[])):
    jobs=[dict(id=name,pcm16Base64=wire(data),metrics=True) for name,data in clips]
    cmd=[str(args.worker.resolve()),"--asr",str(args.asr),*extra]
    run=subprocess.run(cmd,input="".join(json.dumps(row)+"\n" for row in jobs),text=True,capture_output=True,check=True,timeout=180)
    previous_rejected=0
    for line in run.stdout.splitlines():
        row=json.loads(line)
        if "error" in row:
            raise ValueError(row["error"])
        count=row["metrics"]["vadRejected"]
        rows.setdefault(row["id"],{})[mode]={"text":row["text"],"rejected":count>previous_rejected,
                                             "asrLoads":row["metrics"]["asrLoads"],"cumulativeASRCalls":row["metrics"]["asrDecodes"]}
        previous_rejected=count
    assert len(run.stdout.splitlines()) == len(jobs)
sources={kind:hashlib.sha256(path.read_bytes()).hexdigest() for kind,path in
         (("instrumental",args.instrumental),("vocal",args.vocal),("speech",args.speech))}
print(json.dumps({"fileSHA256":sources,"sampleRate":rate,"cases":rows},ensure_ascii=False,indent=2))
