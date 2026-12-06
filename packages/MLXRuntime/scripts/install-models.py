#!/usr/bin/env python3
"""Install pinned Patter model data after an explicit user request."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile
import urllib.request

DEFAULT_ROOT = Path.home() / "Library/Application Support/Patter/Models"


def install(model, root):
    destination = root / model.get("storage", model["kind"])
    if destination.exists():
        for item in model["files"]:
            path = destination / item["path"]
            if path.is_file() and path.stat().st_size == item["size"]:
                with path.open("rb") as data:
                    digest = hashlib.sha256()
                    for block in iter(lambda: data.read(1024 * 1024), b""):
                        digest.update(block)
                    if digest.hexdigest() == item["sha256"]:
                        continue
            raise ValueError(f"Existing {destination} is incomplete or a different model. Choose another --root or move it aside.")
        print(f"Already installed: {destination}")
        return
    with tempfile.TemporaryDirectory(dir=root, prefix=".staging-") as tmp:
        staging = Path(tmp) / destination.name
        staging.mkdir()
        for item in model["files"]:
            name = item["path"]
            if name != Path(name).name or name in (".", ".."):
                raise ValueError("Invalid model manifest path")
            print(f'{model["name"]}: {name} ({item["size"]:,} bytes)', flush=True)
            digest = hashlib.sha256()
            target = staging / name
            with urllib.request.urlopen(item["url"], timeout=90) as response, target.open("xb") as output:
                while block := response.read(1024 * 1024):
                    output.write(block)
                    digest.update(block)
                    if output.tell() > item["size"]:
                        raise ValueError(f"Size mismatch: {name}")
            if target.stat().st_size != item["size"] or digest.hexdigest() != item["sha256"]:
                raise ValueError(f"Verification failed: {name}")
        if adapter := model.get("adapter"):
            (staging / "patter-translation-adapter").write_text(adapter, encoding="utf-8")
        os.rename(staging, destination)
        print(f"Installed: {destination}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    catalog = json.loads((Path(__file__).resolve().parents[1] / "models.json").read_text())
    parser.add_argument("kind", choices=["both"] + [m.get("storage", m["kind"]) for m in catalog])
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    args = parser.parse_args()
    args.root.mkdir(parents=True, exist_ok=True)
    defaults = {"asr", "hy-mt3-18b-4bit"}
    for model in catalog:
        storage = model.get("storage", model["kind"])
        if args.kind == storage or (args.kind == "both" and storage in defaults):
            install(model, args.root)


if __name__ == "__main__":
    main()
