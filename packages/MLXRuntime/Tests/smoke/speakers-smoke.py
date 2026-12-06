#!/usr/bin/env python3
"""Local two-voice, multilingual and MT-only smoke for a Patter worker and installed weights."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import wave

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("worker", type=Path)
parser.add_argument("--diarization", required=True, type=Path)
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


def generate(folder, voice, text):
    audio = folder / (voice + ".wav")
    subprocess.run(["say", "-v", voice, "-o", str(audio), "--file-format=WAVE", "--data-format=LEI16@16000", text], check=True)
    with wave.open(str(audio), "rb") as stream:
        return stream.readframes(stream.getnframes())


def concatenate(path, first, second):
    with wave.open(str(path), "wb") as stream:
        stream.setparams((1, 2, 16000, 0, "NONE", ""))
        stream.writeframes(first + bytes(16000) + second)


def run(arguments, requests):
    result = subprocess.run([str(args.worker.resolve()), *map(str, arguments)],
                            input="".join(json.dumps(req) + "\n" for req in requests),
                            text=True, capture_output=True, timeout=150, check=True)
    replies = [json.loads(line) for line in result.stdout.splitlines()]
    assert [reply["id"] for reply in replies] == [req["id"] for req in requests], replies
    for reply in replies:
        assert not reply.get("error") and not reply.get("translationError"), reply
    return replies


with tempfile.TemporaryDirectory(prefix="patter-speakers-") as location:
    folder = Path(location)
    first = generate(folder, "Samantha", "On Friday, we will meet in the library. I have reserved a table for the afternoon.")
    second = generate(folder, "Daniel", "The train departs at noon. Please remember to take the tickets to the central railway station.")
    chinese = generate(folder, "Tingting", "请在火车站等我。")
    audio, mixed = folder / "alternating.wav", folder / "mixed.wav"
    concatenate(audio, first, second)
    concatenate(mixed, first, chinese)
    clips = [
        dict(id="alternating", audioPath=str(audio), sourceID="source-A-epoch-1", targetLanguage="Chinese"),
        dict(id="source-B", audioPath=str(folder / "Daniel.wav"), sourceID="source-B-epoch-1"),
        dict(id="mixed", audioPath=str(mixed), targetLanguage="English"),
        dict(id="understood", audioPath=str(mixed), targetLanguage="French", skipLanguages=["English", "Chinese"]),
        dict(id="partial", audioPath=str(mixed), targetLanguage="French", skipLanguages=["English"]),
    ]
    turns, independent, mixed_reply, understood, partial = run(
        ["--asr", asr_dir, "--mt", mt_dir, "--diarization", args.diarization], clips)
    a, b = turns["speakerTurns"]
    assert a["speakers"] == [1] and b["speakers"] == [2] and b["start"] >= a["end"], turns
    assert "library" in a["text"].lower() and "图书馆" in a["translation"], a
    assert "train" in b["text"].lower() and "火车" in b["translation"], b
    assert independent["speakerTurns"][0]["speakers"] == [1], independent
    assert set(mixed_reply["languages"]) == {"English", "Chinese"} and "translation" in mixed_reply, mixed_reply
    assert "火车站" in mixed_reply["text"] and "library" in mixed_reply["text"], mixed_reply
    assert "translation" not in understood and "translation" in partial, (understood, partial)
    text, same = run(["--mt", args.models / "hy-mt3-18b-4bit"], [
        dict(id="text", text="The next train leaves at eight.", targetLanguage="Chinese"),
        dict(id="same", text="The next train leaves at eight.", targetLanguage="en"),
    ])
    assert "八" in text["translation"] and "火车" in text["translation"] and "translation" not in same, (text, same)
    print(json.dumps(dict(turns=turns["speakerTurns"], mixed=mixed_reply, text=text), ensure_ascii=False, indent=2))
