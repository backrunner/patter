#!/bin/sh
set -eu
cd "$(dirname "$0")"
swift build -c release
bin_dir=$(swift build -c release --show-bin-path)
app=".build/PatterCaptureProbe.app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
cp "$bin_dir/PatterCaptureProbe" "$app/Contents/MacOS/"
codesign --force --sign "${PATTER_SIGN_IDENTITY:--}" "$app"
# LaunchServices gives the probe its own responsible app identity for TCC.
logs=$(mktemp -d)
trap 'rm -rf "$logs"' EXIT
touch "$logs/out" "$logs/err"
open -nW --env PATTER_CAPTURE_DIAGNOSTICS=1 --stdout "$logs/out" --stderr "$logs/err" "$app"
cat "$logs/out"
cat "$logs/err" >&2
grep -q '^PASS:' "$logs/out"
