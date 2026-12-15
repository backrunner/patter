#!/bin/zsh
set -euo pipefail
ROOT_DIR="${0:A:h}/../.."
cd "$ROOT_DIR"
source scripts/release/env.sh

[[ $# == 1 ]] || release_fail "Usage: scripts/release/verify-dmg.sh <dmg>"
DMG_PATH="${1:A}"
[[ -f "$DMG_PATH" ]] || release_fail "DMG does not exist: $DMG_PATH"

hdiutil verify "$DMG_PATH"
if [[ "$NOTARIZE" == 1 ]]; then
  verify_signature "$DMG_PATH" dmg
  xcrun stapler validate "$DMG_PATH"
  spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"
elif codesign --display "$DMG_PATH" >/dev/null 2>&1; then
  verify_signature "$DMG_PATH" dmg
fi

MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/patter-dmg-check.XXXXXX")"
MOUNTED=0
cleanup() {
  local result=$?
  trap - EXIT INT TERM
  if [[ "$MOUNTED" == 1 ]]; then
    local detached=0
    for attempt in 1 2 3; do
      if hdiutil detach "$MOUNT_DIR"; then detached=1; break; fi
      sleep 2
    done
    if [[ "$detached" == 0 ]]; then
      print -u2 -- "Unable to detach verification volume: $MOUNT_DIR"
      exit 1
    fi
  fi
  # Never recursively delete a mountpoint, even when attach or detach fails.
  rmdir "$MOUNT_DIR" || result=1
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

hdiutil attach "$DMG_PATH" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT_DIR"
MOUNTED=1

[[ -L "$MOUNT_DIR/Applications" && "$(readlink "$MOUNT_DIR/Applications")" == /Applications ]] \
  || release_fail "Missing Applications shortcut."
[[ -s "$MOUNT_DIR/.DS_Store" ]] || release_fail "Missing Finder layout."

DMG_PYTHON="${DMG_TOOLS_DIR:-$ROOT_DIR/dist/.dmg-tools}/bin/python"
if [[ ! -x "$DMG_PYTHON" ]]; then
  DMG_PYTHON="python3"
fi
"$DMG_PYTHON" scripts/release/verify-dmg-layout.py "$MOUNT_DIR"
scripts/release/verify-app.sh "$MOUNT_DIR/Patter.app"
print "Verified DMG contents, layout, architecture, and signatures: $DMG_PATH"
