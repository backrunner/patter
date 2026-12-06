#!/bin/sh
set -eu
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 destination-directory" >&2
    exit 2
fi
mkdir -p "$1"
destination=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
swift package resolve --force-resolved-versions
xcodebuild -scheme PatterMLXRuntime -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -clonedSourcePackagesDirPath .build -derivedDataPath .xcode-build \
    -disableAutomaticPackageResolution -skipPackageUpdates \
    -skipMacroValidation \
    CLANG_ENABLE_CODE_COVERAGE=NO GCC_INSTRUMENT_PROGRAM_FLOW_ARCS=NO build
products=.xcode-build/Build/Products/Release
install -m 755 "$products/patter-mlx-worker" "$destination/patter-mlx-worker"
for resource in "$products"/*.bundle; do
    [ -d "$resource" ] || continue
    ditto "$resource" "$destination/$(basename "$resource")"
done
