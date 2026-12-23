#!/bin/zsh
set -euo pipefail
ROOT_DIR="${0:A:h}/../.."
cd "$ROOT_DIR"
source scripts/release/env.sh

[[ $# == 1 ]] || release_fail "Usage: scripts/release/verify-app.sh <app>"
APP_DIR="${1:A}"
[[ -x "$APP_DIR/Contents/MacOS/Patter" ]] || release_fail "Missing Patter executable."
[[ -x "$APP_DIR/Contents/Helpers/patter-host" ]] || release_fail "Missing patter-host helper."
[[ -x "$APP_DIR/Contents/Helpers/patter-mlx-worker" ]] || release_fail "Missing patter-mlx-worker helper."
[[ -f "$APP_DIR/Contents/Helpers/cohere.metallib" ]] || release_fail "Missing cohere.metallib."
[[ -s "$APP_DIR/Contents/Helpers/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ]] || release_fail "Missing MLX default.metallib."
[[ -s "$APP_DIR/Contents/Resources/Assets.car" ]] || release_fail "Missing compiled asset catalog."
[[ -f "$APP_DIR/Contents/Resources/models.json" ]] || release_fail "Missing models.json."
[[ -f "$APP_DIR/Contents/Resources/Patter.icns" ]] || release_fail "Missing Patter.icns."
[[ -f "$APP_DIR/Contents/Resources/ChromeExtension/manifest.json" ]] || release_fail "Missing bundled ChromeExtension."

python3 - "$APP_DIR/Contents/Info.plist" <<'PY'
import os, plistlib, sys
with open(sys.argv[1], 'rb') as f:
    info = plistlib.load(f)
expected = {
    'CFBundleIdentifier': 'app.patter.mac',
    'CFBundleExecutable': 'Patter',
    'CFBundleShortVersionString': os.environ['VERSION'].split('-')[0],
    'CFBundleVersion': os.environ['BUILD_NUMBER'],
    'PatterReleaseVersion': os.environ['VERSION'],
    'LSMinimumSystemVersion': '14.2',
}
for key, value in expected.items():
    if info.get(key) != value:
        sys.exit(f'{key}: expected {value!r}, found {info.get(key)!r}. Rebuild the app before packaging.')
PY

verify_architectures "$APP_DIR/Contents/MacOS/Patter"
verify_architectures "$APP_DIR/Contents/Helpers/patter-host"
verify_architectures "$APP_DIR/Contents/Helpers/patter-mlx-worker"

python3 - "$APP_DIR" <<'PY'
from pathlib import Path
import subprocess
import sys

app = Path(sys.argv[1])
for rel in ('Contents/MacOS/Patter', 'Contents/Helpers/patter-host', 'Contents/Helpers/patter-mlx-worker'):
    binary = app / rel
    links = subprocess.check_output(['otool', '-L', str(binary)], text=True)
    for line in links.splitlines()[1:]:
        if any(prefix in line for prefix in ('/opt/homebrew/', '/usr/local/', '/opt/local/')):
            sys.exit(f'Disallowed non-system dynamic library in {rel}: {line.strip()}')
PY

verify_signature "$APP_DIR/Contents/Helpers/patter-host" binary
verify_signature "$APP_DIR/Contents/Helpers/patter-mlx-worker" binary
verify_signature "$APP_DIR" app

if [[ "$NOTARIZE" == 1 ]]; then
  xcrun stapler validate "$APP_DIR"
  spctl --assess --type execute --verbose=4 "$APP_DIR"
fi
