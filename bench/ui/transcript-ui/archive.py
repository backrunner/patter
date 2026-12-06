"""Put QA-only search checkpoints alongside the recorded ASR originals in a temporary database."""
import json
import sqlite3
import sys
import uuid
from pathlib import Path

root, events = map(Path, sys.argv[1:])
root.mkdir(parents=True, exist_ok=True)
with sqlite3.connect(root / "transcripts.sqlite") as db:
    db.execute("""CREATE TABLE lines(session TEXT NOT NULL,created REAL NOT NULL,source INTEGER NOT NULL,
        epoch INTEGER NOT NULL,segment INTEGER NOT NULL,name TEXT NOT NULL,start INTEGER NOT NULL,end INTEGER NOT NULL,
        original TEXT NOT NULL,translation TEXT,turns BLOB,origin INTEGER,PRIMARY KEY(session,source,epoch,segment))""")
    records = [json.loads(l) for l in events.read_text().splitlines()]
    start = next(r["clockNS"] for r in records if r["event"] == "session_started")
    rows = sorted((r for r in records if r["event"] == "original"), key=lambda r: (r["startNS"], r["source"], r["segment"]))
    assert len(rows) == 1372 and {r["source"] for r in rows} == {1, 2}
    session = str(uuid.uuid4())
    for i, row in enumerate(rows, start=1):
        name = "QA Lecture" if row["source"] == 1 else "QA Travel"
        marker = f"Archive QA row {i:04d}"
        if i in (1201, 1202):
            marker += " · acrosspage"
        db.execute("INSERT INTO lines VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", (session, 1796374800, row["source"],
                   1, row["segment"], name, row["startNS"], row["endNS"], row["text"], marker, None, start))
    assert {r[0] for r in db.execute("SELECT DISTINCT name FROM lines WHERE translation LIKE '%acrosspage%'")} == {"QA Lecture", "QA Travel"}
