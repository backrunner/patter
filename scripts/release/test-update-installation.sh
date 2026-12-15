#!/bin/zsh
set -euo pipefail
ROOT_DIR="${0:A:h}/../.."
cd "$ROOT_DIR"
source scripts/release/env.sh

[[ "${GITHUB_ACTIONS:-}" == true && "$RELEASE" == 1 ]] \
  || release_fail "Installation smoke tests require a disposable release runner."

configure_signing
configure_notary

# Preserve the exact public release bundle and artifacts. The older fixture is
# private to this job and contains the updater from the same source revision.
SMOKE_DIR="$(mktemp -d "$ROOT_DIR/dist/update-install.XXXXXX")"
mv dist/Patter.app "$SMOKE_DIR/Release.app"
restore_release_app() {
  if [[ -d "$SMOKE_DIR/Release.app" ]]; then
    rm -rf dist/Patter.app
    mv "$SMOKE_DIR/Release.app" dist/Patter.app
  fi
  rm -rf "$SMOKE_DIR"
}
trap restore_release_app EXIT

VERSION=0.0.0-beta.1 BUILD_NUMBER=1 SIGN_IDENTITY="$SIGN_IDENTITY" \
  "$ROOT_DIR/scripts/build-app" release
VERSION=0.0.0-beta.1 BUILD_NUMBER=1 scripts/release/notarize.sh "$ROOT_DIR/dist/Patter.app"
mv dist/Patter.app "$SMOKE_DIR/Fixture.app"
mv "$SMOKE_DIR/Release.app" dist/Patter.app

cargo build -p patter-core --locked
PATTER_UPDATE_INSTALL_FIXTURE="$SMOKE_DIR/Fixture.app" \
PATTER_UPDATE_INSTALL_DMG="$ROOT_DIR/dist/Patter-$VERSION-arm64.dmg" \
PATTER_UPDATE_INSTALL_MANIFEST="$ROOT_DIR/dist/Patter-update.json" \
  swift test -Xlinker -L"$ROOT_DIR/target/debug" --filter testNotarizedUpdateInstallation
