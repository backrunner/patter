# macOS DMG Release Pipeline

Patter distributes signed and notarized Apple Silicon (`arm64`) DMGs via GitHub Releases and `backrunner/homebrew-tap`.

The pipeline builds `Patter.app` (Swift menu bar app, Rust `patter-core` & `patter-host`, Swift/MLX `patter-mlx-worker`, Metal libraries, and Chrome MV3 extension), signs every nested binary and the outer bundle inside-out with Hardened Runtime and a secure timestamp, submits a ZIP of the app to Apple notarization, and staples the accepted ticket to `Patter.app` **before** building the DMG. It then packages a HiDPI Finder-layout DMG, signs, notarizes, and staples the DMG separately, verifies both tickets and Gatekeeper assessments offline, computes the post-stapling SHA-256, and emits `Patter-update.json`.

## GitHub Actions Setup

Configure these repository secrets under **Settings → Secrets and variables → Actions**:

| Secret | Value |
| --- | --- |
| `APPLE_CERTIFICATE` | Base64 of the exported **Developer ID Application** certificate and private key (`.p12`) |
| `APPLE_CERTIFICATE_PASSWORD` | Password protecting the `.p12` |
| `APPLE_SIGNING_IDENTITY` | Full identity, e.g. `Developer ID Application: Your Name (ABCDEFGHIJ)` |
| `APPLE_TEAM_ID` | 10-character Apple Developer Team ID, verified against every signature |
| `APPLE_API_KEY_BASE64` | Base64 of App Store Connect `.p8` key *(or use Apple ID below)* |
| `APPLE_API_KEY_ID` | App Store Connect API Key ID |
| `APPLE_API_ISSUER` | App Store Connect API Issuer UUID |
| `APPLE_ID` | Apple ID for notarization *(fallback if API key secrets are not set)* |
| `APPLE_PASSWORD` | App-specific password for that Apple ID |
| `HOMEBREW_TAP_TOKEN` | Optional PAT with `contents:write` on `backrunner/homebrew-tap` |

`CSC_LINK` and `CSC_KEY_PASSWORD` are accepted as fallbacks for `APPLE_CERTIFICATE` and `APPLE_CERTIFICATE_PASSWORD`. Incomplete credentials fail before compilation.

## Triggering a Release

Push a semantic version tag (`vX.Y.Z` for stable or `vX.Y.Z-beta.N` for beta), or manually dispatch **Release DMG** with an existing tag:

```sh
git tag v0.1.0
git push origin v0.1.0
```

- `CFBundleShortVersionString` uses the numeric base version (`0.1.0`), `CFBundleVersion` uses the CI run/attempt number, and `PatterReleaseVersion` stores the full release version (`0.1.0` or `0.1.0-beta.1`).
- The workflow creates a **draft GitHub Release** containing:
  - `Patter-<version>-arm64.dmg`
  - `Patter-<version>-arm64.dmg.sha256`
  - `Patter-update.json`
- Beta tags are marked as prereleases. Reruns may update draft assets; already published releases are never overwritten.
- Once a stable release is published on GitHub, **Update Homebrew Tap** automatically updates `Casks/patter.rb` in `backrunner/homebrew-tap`.

## Local Packaging Commands

Build and inspect an ad-hoc signed local DMG without Apple credentials:

```sh
SIGN_IDENTITY=- make package-dmg
```

Build a signed and notarized release DMG locally using a keychain notary profile:

```sh
xcrun notarytool store-credentials patter-notary \
  --apple-id 'you@example.com' --team-id 'ABCDEFGHIJ'

VERSION=0.1.0 BUILD_NUMBER=1 \
APPLE_TEAM_ID=ABCDEFGHIJ \
SIGN_IDENTITY='Developer ID Application: Your Name (ABCDEFGHIJ)' \
NOTARY_PROFILE=patter-notary \
make release-dmg
```

`make release-dmg` requires Developer ID signing, `arm64`, Team ID verification, and successful notarization. It cannot be downgraded with `SIGN_IDENTITY=-` or `NOTARIZE=0`.

## Verification Gates

- Rust tests (`cargo test --workspace --locked`), Swift tests (`CaptureKit` + `PatterTests`), and Python failure-gate tests (`make test-packaging`).
- Inside-out `codesign --verify --deep --strict` and Hardened Runtime / Team ID / timestamp verification on `Patter.app`, `Contents/Helpers/patter-host`, and `Contents/Helpers/patter-mlx-worker`.
- `otool -L` verification that no non-system (`/opt/homebrew`, `/usr/local`) dynamic libraries are linked.
- Offline `xcrun stapler validate` and Gatekeeper `spctl --assess` on both `Patter.app` and the DMG.
- Read-only DMG mount verification of the `Applications` symlink, HiDPI `.background.tiff`, `.DS_Store` Finder window geometry, and icon coordinates (without Finder automation permission).
- Release CI builds a private `0.0.0-beta.1` fixture app and executes `scripts/release/test-update-installation.sh` to verify real notarized replacement and relaunch in both `/Applications` and `~/Applications` before creating the draft release.

See [Automatic Updates](auto-updates.md) for the in-app updater design and channel rules.
