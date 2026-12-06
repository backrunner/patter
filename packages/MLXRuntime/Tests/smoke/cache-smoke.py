#!/usr/bin/env python3
"""Use real MLX and growing PCM windows to verify content reuse, scope, and model residency."""
import argparse
import base64
import json
from pathlib import Path
import subprocess
import tempfile
import wave

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("worker", type=Path)
parser.add_argument("--models", type=Path, default=Path.home() / "Library/Application Support/Patter/Models")
args = parser.parse_args()


def resolve_model(root: Path, kind: str, candidates: list[str]) -> Path:
    sel_file = root / "selection.json"
    if sel_file.is_file():
        chosen = json.loads(sel_file.read_text()).get(kind)
        if chosen and (root / chosen).is_dir():
            return root / chosen
    for name in candidates:
        if (root / name).is_dir():
            return root / name
    return root / candidates[0]


asr_dir = resolve_model(args.models, "asr", ["qwen3-asr-17b", "qwen3-asr-17b-8bit", "asr", "qwen3-asr-06b-8bit"])
mt_dir = resolve_model(args.models, "mt", ["hy-mt3-18b-4bit", "hy-mt3-18b-8bit", "hy-mt3-7b-4bit", "hy-mt3-7b-8bit"])

with tempfile.TemporaryDirectory(prefix="patter-cache-") as name:
    def audio(voice, sentence):
        path = Path(name) / (voice + ".wav")
        subprocess.run(["say", "-v", voice, "-o", str(path), "--file-format=WAVE", "--data-format=LEI16@16000", sentence], check=True)
        with wave.open(str(path)) as f:
            return f.readframes(f.getnframes())

    a = audio("Samantha", "On Friday, we will meet in the library. I have reserved a table for the afternoon.")
    b = audio("Daniel", "The train departs at noon. Please remember to bring your ticket.")
    # The first utterance and the following pause are byte-identical in both windows.
    growing = a + bytes(32000) + b[:48000]
    final = a + bytes(32000) + b
    def row(identifier, pcm, scope, draft, target=None):
        request = dict(id=identifier, pcm16Base64=base64.b64encode(pcm).decode(), cacheScope=scope,
                       isDraft=draft, metrics=True)
        if target:
            request["targetLanguage"] = target
        return request
    requests = [row("draft", growing, "A:1:5", True),
                row("extended", final, "A:1:5", True),
                row("other-source", final, "B:1:5", False),
                row("final", final, "A:1:5", False, "Chinese"),
                row("after-final", final, "A:1:5", False, "Chinese")]
    process = subprocess.run([str(args.worker.resolve()), "--asr", str(asr_dir), "--mt", str(mt_dir)],
                             input="".join(json.dumps(r)+"\n" for r in requests), capture_output=True,
                             check=True, text=True, timeout=180)
    replies = [json.loads(line) for line in process.stdout.splitlines()]
    assert [r["id"] for r in replies] == [r["id"] for r in requests]
    for reply in replies:
        assert reply.get("text") and not reply.get("translationError"), reply
    m = [r["metrics"] for r in replies]
    assert m[0]["asrCacheHits"] == 0 and m[1]["asrCacheHits"] > 0 and m[1]["asrDecodes"] > m[0]["asrDecodes"], m
    assert m[2]["asrCacheHits"] == m[1]["asrCacheHits"] and m[2]["asrDecodes"] > m[1]["asrDecodes"], m
    assert m[3]["asrCacheHits"] > m[2]["asrCacheHits"] and m[3]["asrDecodes"] == m[2]["asrDecodes"], m
    assert m[4]["asrCacheHits"] == m[3]["asrCacheHits"] and m[4]["asrDecodes"] > m[3]["asrDecodes"], m
    assert [r["mtLoads"] for r in m] == [0,0,0,1,1] and all(r["asrLoads"] == 1 for r in m), m
    assert replies[1]["text"] == replies[2]["text"] == replies[3]["text"] == replies[4]["text"]
    print(json.dumps([dict(id=r["id"], **r["metrics"]) for r in replies], indent=2))
