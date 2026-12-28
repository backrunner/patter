#!/usr/bin/env python3
"""Test written-text MT independently of ASR, including subject retention in short OCR lines."""
import argparse
import json
from pathlib import Path
import re
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("worker", type=Path)
parser.add_argument("--mt", type=Path, default=Path.home() / "Library/Application Support/Patter/Models/hy-mt3-18b-4bit")
args = parser.parse_args()
# One expression per fact; allow alternate Chinese wording and word order.
cases = [
    ("The library opens on Friday.", ["图书馆", "周五|星期五", "开"]),
    ("The train leaves at noon.", ["火车|列车", "中午|正午", "发车|出发"]),
    ("The train does not leave today.", ["火车|列车", "今天", "不|没"]),
    ("No, the library is not closed.", ["图书馆", "没.{0,3}关|不.{0,3}关|开着"]),
    ("The invoice total is 42 euros.", ["发票", "42", "欧元"]),
    ("The train leaves for Boston at ten on Tuesday.", ["周二|星期二", "10点|十点", "(往|向|去|到).{0,8}波士顿"]),
    ("Please bring two notebooks to the meeting on Friday.", ["两本|2本", "笔记本", "周五|星期五", "会议|开会"]),
    ("This gate will not open before ten.", [
        "门", r"(?<![零〇一二三四五六七八九十百\d])(?:十|10)\s*点(?:钟)?\s*[之以]?前", r"[不没][^。！？；]*开",
    ]),
    ("No.", ["不|否"]),
    ("Yes.", ["是|对|好"]),
]
requests = [dict(id=str(i), text=source, targetLanguage="Chinese") for i,(source,_) in enumerate(cases)]
process = subprocess.run([str(args.worker.resolve()), "--mt", str(args.mt)], input="".join(json.dumps(x)+"\n" for x in requests),
                         capture_output=True, text=True, check=True, timeout=120)
rows = [json.loads(l) for l in process.stdout.splitlines()]
assert len(rows) == len(requests)
for i, (row, (source, patterns)) in enumerate(zip(rows, cases)):
    translation = row.get("translation", "")
    assert row["id"] == str(i) and row["text"] == source and all(re.search(p, translation) for p in patterns), (row, patterns)
    assert "下周五" not in translation
print(json.dumps([{"text":r["text"],"translation":r["translation"]} for r in rows], indent=2, ensure_ascii=False))
