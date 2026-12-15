#!/bin/zsh
set -euo pipefail
ROOT_DIR="${0:A:h}/../.."
cd "$ROOT_DIR"
source scripts/release/env.sh

configure_signing
if [[ "$NOTARIZE" == 1 ]]; then configure_notary; fi

APP_DIR="$ROOT_DIR/dist/Patter.app"
if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  VERSION="$VERSION" BUILD_NUMBER="$BUILD_NUMBER" SIGN_IDENTITY="$SIGN_IDENTITY" \
    "$ROOT_DIR/scripts/build-app" release
  if [[ "$NOTARIZE" == 1 ]]; then
    scripts/release/notarize.sh "$APP_DIR"
  fi
fi

scripts/release/verify-app.sh "$APP_DIR"

DMG_TOOLS_DIR="${DMG_TOOLS_DIR:-$ROOT_DIR/dist/.dmg-tools}"
if [[ ! -x "$DMG_TOOLS_DIR/bin/dmgbuild" ]]; then
  python3 -m venv "$DMG_TOOLS_DIR"
  "$DMG_TOOLS_DIR/bin/pip" install --quiet -r scripts/release/dmg-requirements.txt
fi

BG_DIR="$ROOT_DIR/dist/.dmg-background"
swift scripts/release/render-dmg-background.swift "$BG_DIR"

DMG_PATH="$ROOT_DIR/dist/Patter-${VERSION}-arm64.dmg"
STAGE_DIR="$(mktemp -d "$ROOT_DIR/dist/dmg-package.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGED_DMG="$STAGE_DIR/${DMG_PATH:t}"

"$DMG_TOOLS_DIR/bin/dmgbuild" \
  -s scripts/release/dmg-settings.py \
  -D app="$APP_DIR" \
  -D background="$BG_DIR/background.png" \
  -D icon="$APP_DIR/Contents/Resources/Patter.icns" \
  "Patter" "$STAGED_DMG"

if [[ "$SIGN_IDENTITY" != "-" ]]; then
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$STAGED_DMG"
fi

if [[ "$NOTARIZE" == 1 ]]; then
  scripts/release/notarize.sh "$STAGED_DMG"
else
  print "Local DMG only (not notarized), app signed with: $SIGN_IDENTITY"
fi

DMG_TOOLS_DIR="$DMG_TOOLS_DIR" scripts/release/verify-dmg.sh "$STAGED_DMG"
(cd "$STAGE_DIR" && shasum -a 256 "${DMG_PATH:t}" > "${DMG_PATH:t}.sha256")

if [[ "$RELEASE" == 1 ]]; then
  python3 scripts/release/generate-update-manifest.py "$APP_DIR" "$STAGED_DMG" \
    --team "$APPLE_TEAM_ID" --output "$STAGE_DIR/Patter-update.json"
fi

mv "$STAGED_DMG" "$DMG_PATH"
mv "$STAGE_DIR/${DMG_PATH:t}.sha256" "$DMG_PATH.sha256"
if [[ "$RELEASE" == 1 ]]; then
  mv "$STAGE_DIR/Patter-update.json" "$ROOT_DIR/dist/Patter-update.json"
fi

print "DMG: $DMG_PATH"
