#!/usr/bin/env python3
"""Check optional MLX speech gating against four non-speech inputs and five positive controls."""
import argparse
from array import array
import base64
import json
import math
from pathlib import Path
import random
import subprocess
import tempfile
import time
import wave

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
parser.add_argument("--vad", required=True, type=Path)
parser.add_argument("--asr", type=Path, default=default_asr())
args = parser.parse_args()
rate = 16_000
randomizer = random.Random(1212)


def spoken(folder, voice, text):
    path = folder/(voice+".wav")
    subprocess.run(["say","-v",voice,"-o",str(path),"--file-format=WAVE","--data-format=LEI16@16000",text],check=True)
    with wave.open(str(path)) as stream:
        pcm = array("h")
        pcm.frombytes(stream.readframes(stream.getnframes()))
        return pcm


def note(i):
    t = i/rate
    phase = t%0.3
    frequency = (261.63,329.63,392,440,349.23,293.66,392,329.63)[int(t/0.3)%8]
    harmonics = sum(math.sin(2*math.pi*h*frequency*phase+0.3*h)/h**2 for h in (1,2,3,4))
    return int(9000*min(1,phase*140)*math.exp(-3.5*phase)*harmonics+1000*math.sin(2*math.pi*130.81*t))


def probe(samples, vad):
    cmd = [str(args.worker.resolve()),"--asr",str(args.asr)]
    if vad:
        cmd += ["--vad",str(args.vad)]
    result = {}
    with subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as worker:
        for label,pcm in samples.items():
            request = dict(id=label,pcm16Base64=base64.b64encode(array("h",pcm).tobytes()).decode(),metrics=True)
            start = time.perf_counter()
            worker.stdin.write(json.dumps(request)+"\n")
            worker.stdin.flush()
            row = json.loads(worker.stdout.readline())
            assert row["id"] == label and not row.get("error"),row
            result[label] = dict(text=row["text"], wallMs=round(1000*(time.perf_counter()-start),1), metrics=row["metrics"])
        worker.stdin.close()
        worker.wait(timeout=20)
        assert worker.returncode == 0
    return result


with tempfile.TemporaryDirectory(prefix="patter-neural-vad-") as scratch:
    folder = Path(scratch)
    speech = spoken(folder,"Samantha","The library opens on Friday.")
    samples = dict(instrumental=[note(i) for i in range(rate*5)],
                   sine=[int(6500*math.sin(2*math.pi*440*i/rate)) for i in range(rate*3)],
                   noise=[randomizer.randrange(-2500,2501) for _ in range(rate*3)],silence=[0]*(rate*3),
                   speech=speech,lowSpeech=[int(x*0.08) for x in speech],
                   speechWithMusic=[max(-32768,min(32767,int(x*.7)+note(i)//3)) for i,x in enumerate(speech)],
                   short=spoken(folder,"Daniel","No!"),chinese=spoken(folder,"Tingting","请在火车站等我。"))
    baseline,gated = probe(samples,False),probe(samples,True)
    for label in ("instrumental","sine","noise","silence"):
        row = gated[label]
        assert row["text"] == "" and row["metrics"]["asrLoads"] == 0 and row["metrics"]["asrDecodes"] == 0,row
    for label,word in [("speech","library"),("lowSpeech","library"),("speechWithMusic","library"),("short","no"),("chinese","火车站")]:
        assert gated[label]["text"] == baseline[label]["text"] and word in gated[label]["text"].lower(),gated[label]
    assert gated["chinese"]["metrics"]["vadRejected"] == 4
    print(json.dumps(dict(withoutGate=baseline,withGate=gated),ensure_ascii=False,indent=2))
