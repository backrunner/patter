#!/bin/zsh
# Validate GitHub release secrets before compiling, without printing secret values.
set -euo pipefail
ROOT_DIR="${0:A:h}/../.."
cd "$ROOT_DIR"
source scripts/release/env.sh

for name in APPLE_CERTIFICATE APPLE_CERTIFICATE_PASSWORD APPLE_SIGNING_IDENTITY APPLE_TEAM_ID; do
  [[ -n "${(P)name:-}" ]] || release_fail "Missing GitHub secret: $name"
done
[[ "$APPLE_TEAM_ID" =~ '^[A-Z0-9]{10}$' ]] || release_fail "APPLE_TEAM_ID must be a 10-character team identifier."
[[ "$APPLE_SIGNING_IDENTITY" == 'Developer ID Application: '*" (${APPLE_TEAM_ID})" ]] \
  || release_fail "APPLE_SIGNING_IDENTITY must be a Developer ID Application identity for APPLE_TEAM_ID."

api_key_count=0
for name in APPLE_API_KEY_BASE64 APPLE_API_KEY_ID APPLE_API_ISSUER; do
  [[ -z "${(P)name:-}" ]] || api_key_count=$((api_key_count + 1))
done

apple_id_count=0
for name in APPLE_ID APPLE_PASSWORD; do
  [[ -z "${(P)name:-}" ]] || apple_id_count=$((apple_id_count + 1))
done

if (( api_key_count > 0 && api_key_count < 3 )); then
  release_fail "APPLE_API_KEY_BASE64, APPLE_API_KEY_ID, and APPLE_API_ISSUER must all be configured together."
elif (( api_key_count == 3 )); then
  print 'Release signing secrets and App Store Connect API key notarization credentials are configured.'
elif (( apple_id_count == 2 )); then
  print 'Release signing secrets and Apple ID notarization credentials are configured.'
else
  if (( apple_id_count > 0 && apple_id_count < 2 )); then
    for name in APPLE_ID APPLE_PASSWORD; do
      [[ -n "${(P)name:-}" ]] || release_fail "Missing GitHub secret: $name"
    done
  fi
  release_fail "Configure either App Store Connect API key secrets (APPLE_API_KEY_BASE64, APPLE_API_KEY_ID, APPLE_API_ISSUER) or Apple ID secrets (APPLE_ID, APPLE_PASSWORD)."
fi
