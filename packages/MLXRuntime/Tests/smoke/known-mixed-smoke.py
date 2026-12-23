#!/usr/bin/env python3
"""Check that understanding every sentence bypasses all translation work, including weight loading."""

import argparse
import json
import subprocess
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("worker", type=Path)
parser.add_argument("--mt", type=Path, default=Path.home() / "Library/Application Support/Patter/Models/hy-mt3-18b-4bit")
args = parser.parse_args()
text = "Everyone agreed to put a small table by the window. Nous nous sommes retrouvés devant le restaurant."
requests = [
    {"id": "known", "text": text, "targetLanguage": "Italian", "skipLanguages": ["English", "French"]},
    {
        "id": "script",
        "text": "這個星期五圖書館開放。",
        "sourceLanguage": "Chinese",
        "targetLanguage": "zh-Hans",
    },
    {"id": "some", "text": text, "targetLanguage": "Chinese", "skipLanguages": ["English"]},
]
for request in requests:
    request.update(metrics=True, emitOriginal=True)


def run(flags, jobs):
    result = subprocess.run(
        [str(args.worker.resolve()), *map(str, flags)],
        input="".join(json.dumps(j) + "\n" for j in jobs),
        text=True,
        capture_output=True,
        check=True,
        timeout=90,
    )
    return [json.loads(s) for s in result.stdout.splitlines()]


# Even without a translator configured, both understood branches complete locally.
for flags in (["--asr", "/unused"], ["--mt", args.mt]):
    first, script = run(flags, requests[:2])
    assert first["id"] == "known" and first["text"] == text and "translation" not in first
    assert script["id"] == "script" and script["translation"] == "这个星期五图书馆开放。"
    for reply in (first, script):
        assert not reply.get("error") and not reply.get("translationError") and "stage" not in reply
        assert reply["metrics"]["mtLoads"] == reply["metrics"]["mtDecodes"] == 0
known, script, original, *partials, final = run(["--mt", args.mt], requests)
assert original["stage"] == "original" and original["id"] == "some"
assert all(row.get("stage") == "partial" and row["id"] == "some" and row["translation"].startswith("Everyone agreed")
           for row in partials), partials
assert final["id"] == "some" and "stage" not in final
assert final["translation"].startswith("Everyone agreed") and "餐" in final["translation"], final
assert final["metrics"]["mtDecodes"] == final["metrics"]["mtLoads"] == 1, final
print(json.dumps({"known": known, "script": script, "partial": final}, ensure_ascii=False, indent=2))
