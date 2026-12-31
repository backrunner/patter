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
build_runtime() {
    xcodebuild "$@" -scheme patter-mlx-worker -configuration Release \
    -destination 'platform=macOS,arch=arm64' \
    -clonedSourcePackagesDirPath .build -derivedDataPath .xcode-build \
    -disableAutomaticPackageResolution -skipPackageUpdates \
    -skipMacroValidation \
    CLANG_ENABLE_CODE_COVERAGE=NO GCC_INSTRUMENT_PROGRAM_FLOW_ARCS=NO build
}
products=.xcode-build/Build/Products/Release
metal="$products/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"

# Use the pinned frontend's precise Metal settings only for the extra library.
# Restore stock MLX settings for the worker, bundled resources and derived products.
build_runtime -xcconfig .build/checkouts/mlx-audio-swift/Config/MLX.xcconfig
install -m 644 "$metal" "$destination/cohere.metallib"
build_runtime
install -m 755 "$products/patter-mlx-worker" "$destination/patter-mlx-worker"
for resource in "$products"/*.bundle; do
    [ -d "$resource" ] || continue
    ditto "$resource" "$destination/$(basename "$resource")"
done
