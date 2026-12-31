.DEFAULT_GOAL := build
.PHONY: build build-dev test test-rust test-swift test-packaging package-dmg release-dmg clean
.PHONY: ios-prepare ios-build ios-test ios-run ios-preview

ios-prepare:
	./scripts/ios prepare

ios-build:
	./scripts/ios build

ios-test:
	./scripts/ios test

ios-run:
	./scripts/ios run

ios-preview:
	PATTER_SIMULATOR= CONFIGURATION=Release ./scripts/ios build
	./scripts/ios-fixtures --samples-only
	./scripts/package-ios-preview

build:
	./scripts/build-app release

build-dev:
	./scripts/build-dev

test: test-rust test-swift test-packaging

test-rust:
	cargo test --workspace --locked

test-swift:
	cargo build -p patter-core --locked
	swift test --package-path packages/CaptureKit
	swift test -Xlinker -L"$(PWD)/target/debug"

test-packaging:
	python3 -m unittest discover -s Tests/PackagingTests -v

package-dmg:
	./scripts/release/package-dmg.sh

release-dmg:
	RELEASE=1 ./scripts/release/package-dmg.sh

clean:
	./scripts/clean
