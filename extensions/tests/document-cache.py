#!/usr/bin/env python3
"""Count actual chat/completions calls for the packaged native host using synthetic document sessions."""
import argparse
import collections
import http.server
import json
import os
from pathlib import Path
import selectors
import struct
import subprocess
import tempfile
import threading
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path)
args = parser.parse_args()
app = args.app.resolve(strict=True)
origin = "chrome-extension://jaiikgpdodnpbamlkgbndjmgiblffmml/"
calls = collections.Counter()


class Endpoint(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        assert self.path == "/v1/chat/completions"
        phrase = request["messages"][-1]["content"]
        assert phrase == "The library opens on Friday."
        calls[phrase] += 1
        body = json.dumps({"choices": [{"message": {"content": f"translation {calls[phrase]}"}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def next_row(process):
    with selectors.DefaultSelector() as poll:
        poll.register(process.stdout, selectors.EVENT_READ)
        assert poll.select(15), "Timed out waiting for native host"
    header = process.stdout.read(4)
    assert len(header) == 4, "Native host disconnected"
    return json.loads(process.stdout.read(struct.unpack("<I", header)[0]))


def send(process, action, tab, session, **kwargs):
    message = dict(type=action, tab=tab, session=session, id=str(uuid.uuid4()), **kwargs)
    payload = json.dumps(message).encode()
    process.stdin.write(struct.pack("<I", len(payload)) + payload)
    process.stdin.flush()
    row = next_row(process)
    assert row.get("id") == message["id"] and "error" not in row, row
    return row.get("translation")


with tempfile.TemporaryDirectory(prefix="patter-doc-cache-") as scratch, http.server.ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        support = Path(scratch) / "Library/Application Support"
        (support / "Patter").mkdir(parents=True)
        (support / "Patter/ChromeExtension").symlink_to(app / "Contents/Resources/ChromeExtension")
        executable = str(app / "Contents/MacOS/Patter")
        manifest = support / "Google/Chrome/NativeMessagingHosts/app.patter.chrome.json"
        manifest.parent.mkdir(parents=True)
        registration = dict(name="app.patter.chrome", description="Local QA", type="stdio", path=executable, allowed_origins=[origin])
        profile_id = str(uuid.uuid4())
        device = dict(id=profile_id, name="Synthetic loopback", baseURL=f"http://127.0.0.1:{server.server_port}/v1", asrModel="unused", mtModel="test")
        route = json.dumps(dict(devices=[device], stages=dict(mt=profile_id), overrides={})).encode().hex()
        arguments = [executable, origin, "-inferenceEndpoints.v1", "<" + route + ">", "-excludedSources", "()", "-saveTranscripts", "NO"]

        def launch():
            manifest.write_text(json.dumps(registration))
            return subprocess.Popen(arguments, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    env=dict(os.environ, HOME=scratch, CFFIXED_USER_HOME=scratch))

        a, b, navigated = (str(uuid.uuid4()) for _ in range(3))
        text = {"text": "The library opens on Friday."}
        with launch() as p:
            try:
                send(p, "open", 11, a, target="Japanese")
                send(p, "open", 12, b, target="Japanese")
                assert send(p, "text", 11, a, **text) == "translation 1"
                assert send(p, "text", 11, a, **text) == "translation 1"
                assert send(p, "text", 12, b, **text) == "translation 2"
                assert send(p, "text", 11, a, **text) == "translation 1"
                send(p, "stopText", 11, a)
                assert send(p, "text", 11, a, **text) == "translation 3"
                send(p, "close", 11, a)
                send(p, "open", 11, navigated, target="Japanese")
                assert send(p, "text", 11, navigated, **text) == "translation 4"
                manifest.unlink()
                assert next_row(p) == {"event": "revoked"}
                assert p.wait(5) == 0
            finally:
                if p.poll() is None:
                    p.terminate()
        with launch() as p:
            try:
                send(p, "open", 11, a, target="Japanese")
                assert send(p, "text", 11, a, **text) == "translation 5"
            finally:
                p.stdin.close()
                if p.wait(5) != 0:
                    raise RuntimeError("Native host did not exit cleanly")
        assert sum(calls.values()) == 5
        print("PASS: seven text requests produced five loopback MT calls across duplicate blocks, two tabs, text disable, navigation and revocation/re-registration.")
    finally:
        server.shutdown()
