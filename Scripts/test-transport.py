#!/usr/bin/env python3
"""Developer hardware test: stream an Annex-B H264 clip with AUD markers at 60fps.

Requires Python only; create the input fixture separately. No FFmpeg is used by
MacCast or this test. Reports receiver status; does not claim visual verification.
"""
import argparse
import json
import pathlib
import re
import secrets
import struct
import subprocess
import threading
import time
import urllib.request

parser = argparse.ArgumentParser()
parser.add_argument("clip", type=pathlib.Path)
parser.add_argument("--receiver", required=True)
parser.add_argument("--seconds", type=int, default=60)
args = parser.parse_args()
root = pathlib.Path(__file__).resolve().parent.parent
bin_dir = root / "dist/MacCast.app/Contents/MacOS"
nals = [nal for nal in re.split(b"\x00\x00\x00?\x01", args.clip.read_bytes()) if nal]
frames, frame = [], []
for nal in nals:
    if nal[0] & 31 == 9 and frame:
        frames.append(b"".join(struct.pack(">I", len(n)) + n for n in frame))
        frame = []
    frame.append(nal)
if frame:
    frames.append(b"".join(struct.pack(">I", len(n)) + n for n in frame))
assert len(frames) > 30, "Fixture must contain AUD-separated frames"
process = subprocess.Popen([str(bin_dir / "MacCastTransport"), "-receiver", args.receiver,
                            "-token", secrets.token_hex(16)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
url = json.loads(process.stdout.readline())["url"]
print("Transport ready; clip frames:", len(frames), flush=True)
errors = []

def feed():
    start = time.monotonic()
    try:
        for i in range(args.seconds * 60):
            payload = frames[i % len(frames)]
            process.stdin.write(struct.pack(">II", (i+1)*1500, len(payload)) + payload)
            process.stdin.flush()
            time.sleep(max(0, start + (i+1)/60 - time.monotonic()))
    except Exception as error:
        errors.append(str(error))

thread = threading.Thread(target=feed, daemon=True)
thread.start()
try:
    for i in range(max(1, args.seconds // 5)):
        time.sleep(5)
        status = subprocess.run([str(bin_dir / "go-chromecast"), "-a", args.receiver, "status"],
                                capture_output=True, text=True, timeout=8)
        print(f"{(i+1)*5}s: {status.stdout.strip()}", flush=True)
        if process.poll() is not None:
            raise RuntimeError(f"Bridge exited {process.returncode}; feed errors: {errors}")
        if i >= 1 and ("(PLAYING)" not in status.stdout or url not in status.stdout):
            raise RuntimeError("Receiver did not sustain playback of this session")
        with urllib.request.urlopen(url.replace("live.m3u8", "metrics"), timeout=3) as response:
            print(response.read().decode().strip(), flush=True)
    thread.join(timeout=5)
finally:
    process.terminate()
    process.wait(timeout=5)
    state = subprocess.run([str(bin_dir / "go-chromecast"), "-a", args.receiver, "status"], capture_output=True, text=True, timeout=8)
    if url in state.stdout:
        subprocess.run([str(bin_dir / "go-chromecast"), "-a", args.receiver, "stop"], timeout=8)
