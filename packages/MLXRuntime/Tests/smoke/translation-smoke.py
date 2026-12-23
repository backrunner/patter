#!/usr/bin/env python3
"""Check sentence coverage with the pinned, locally installed ASR and MT models."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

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

# Each expression represents one fact, allowing more than one Chinese rendering.
cases = [
    ("library", "Samantha", "The library opens on Friday. We will meet in the library.",
     ["图书馆", "周五|星期五|礼拜五", "开", "见面|会面|碰面|集合|会合"]),
    ("train", "Daniel", "The train leaves at noon. I am waiting at the station.",
     ["火车|列车", "中午|正午", "发车|出发|开出", "车站|站台", "等"]),
    ("boston", "Samantha", "The train leaves for Boston at ten on Tuesday.",
     ["周二|星期二|礼拜二", "10点|十点", "(往|到|向)[^。]*波士顿"]),
    ("notebooks", "Daniel", "Please bring two notebooks to the meeting on Friday.",
     ["两本|2本", "笔记本", "周五|星期五|礼拜五", "会议|开会"]),
    ("yes", "Samantha", "Yes.", ["是|对|好|嗯"]),
    ("no", "Samantha", "No!", ["不|否|没有"]),
    ("stop", "Samantha", "Stop!", ["停|住手"]),
    ("wait", "Samantha", "Wait!", ["等|稍候"]),
    ("welcome", "Samantha", "Welcome!", ["欢迎"]),
    ("thanks", "Samantha", "Thanks!", ["谢"]),
    ("never", "Samantha", "Never.", ["不|从未|没有"]),
    ("maybe", "Samantha", "Maybe?", ["可能|或许|也许"]),
]

with tempfile.TemporaryDirectory(prefix="patter-translation-") as folder:
    requests = []
    for source, voice, text, _ in cases:
        audio = Path(folder) / (source + ".wav")
        subprocess.run(["say", "-v", voice, "-r", "160", "-o", str(audio),
                        "--file-format=WAVE", "--data-format=LEI16@16000", text], check=True)
        requests.append(dict(id=source, audioPath=str(audio), targetLanguage="Chinese"))
    requests.append({**requests[0], "id": "same-language", "targetLanguage": "English", "emitOriginal": True})
    hidden = {**requests[0], "id": "hidden", "nativeLanguage": "English",
              "allowNativeCaptions": False, "emitOriginal": True}
    requests.extend([hidden, {**hidden, "id": "hidden-draft", "isDraft": True},
                     {**hidden, "id": "reverse", "alternateTargetLanguage": "English"}])
    result = subprocess.run(
        [str(args.worker.resolve()), "--asr", str(asr_dir), "--mt", str(mt_dir)],
        input="".join(json.dumps(request) + "\n" for request in requests),
        text=True, stdout=subprocess.PIPE, check=True, timeout=180,
    )
    events = [json.loads(line) for line in result.stdout.splitlines()]
    replies = [row for row in events if not row.get("stage")]

if [row["id"] for row in replies] != [row["id"] for row in requests]:
    raise SystemExit("Unexpected response IDs or duplicate replies")
for (source, _, _, facts), row in zip(cases, replies):
    translation = row.get("translation", "")
    missing = [pattern for pattern in facts if not re.search(pattern, translation)]
    if missing or (source == "notebooks" and re.search("下周|下星期|下个星期", translation)):
        raise SystemExit(f"{source}: check meaning: {translation!r}; missing facts: {missing}")
same = replies[len(cases)]
if not same.get("text") or same.get("language") != "English" or any(
    field in same for field in ("translation", "error", "translationError", "stage")
):
    raise SystemExit(f"Unexpected same-language response: {same}")
for row in events:
    if row["id"].startswith("hidden") and (row.get("stage") or row.get("text") != "" or row.get("translation")):
        raise SystemExit(f"Hidden native speech leaked: {row}")
if "图书馆" not in replies[-1].get("translation", ""):
    raise SystemExit(f"Bidirectional translation was suppressed: {replies[-1]}")
print(f"{len(cases)} English-to-Chinese fixtures, same-language skip, hidden speech and bidirectional MT passed.")
