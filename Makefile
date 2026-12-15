.PHONY: build build-dev test test-rust test-swift test-packaging package-dmg release-dmg clean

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
