#!/bin/zsh
set -euo pipefail
ROOT_DIR="${0:A:h}/../.."
cd "$ROOT_DIR"
source scripts/release/env.sh

[[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted && "$RELEASE" == 1 ]] \
  || release_fail "Installation smoke tests require a disposable GitHub-hosted release runner."

configure_signing
configure_notary

# Build the older fixture in isolation. Never move or rebuild the release app in dist/.
SMOKE_DIR="$(mktemp -d "$ROOT_DIR/dist/update-install.XXXXXX")"
trap 'rm -rf "$SMOKE_DIR"' EXIT
VERSION=0.0.0-beta.1 BUILD_NUMBER=1 SIGN_IDENTITY="$SIGN_IDENTITY" \
  "$ROOT_DIR/scripts/build-app" release --install "$SMOKE_DIR"
VERSION=0.0.0-beta.1 BUILD_NUMBER=1 scripts/release/notarize.sh "$SMOKE_DIR/Patter.app"

unset APPLE_ID APPLE_PASSWORD APPLE_API_KEY_PATH APPLE_API_KEY_ID APPLE_API_ISSUER
cargo build -p patter-core --locked
PATTER_UPDATE_INSTALL_FIXTURE="$SMOKE_DIR/Patter.app" \
PATTER_UPDATE_INSTALL_DMG="$ROOT_DIR/dist/Patter-$VERSION-arm64.dmg" \
PATTER_UPDATE_INSTALL_MANIFEST="$ROOT_DIR/dist/Patter-update.json" \
  swift test -Xlinker -L"$ROOT_DIR/target/debug" --filter testNotarizedUpdateInstallation
[[ -f "$SMOKE_DIR/installed-version" && "$(<"$SMOKE_DIR/installed-version")" == "$VERSION" ]] \
  || release_fail "Installation test did not confirm both destinations for $VERSION."
