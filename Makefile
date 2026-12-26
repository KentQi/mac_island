SHELL := /bin/bash
ARM_APP := dist/Mac Island.app
INTEL_APP := dist/Mac Island-Intel.app

# macOS 自带 GNU make 3.81 没有 .WAIT；全局串行化，避免并行 make 时
# 两个 build.sh / make_dmg.sh 同时改动 dist/。
.NOTPARALLEL:

.PHONY: build run stop clean icon dmg dmg-arm64 dmg-intel

build:
	./build.sh

run: build
	open "$(ARM_APP)"

stop:
	-@pkill -f "^$(CURDIR)/$(ARM_APP)/Contents/MacOS/MacIsland$$" >/dev/null 2>&1 || true
	-@pkill -f "^$(CURDIR)/$(INTEL_APP)/Contents/MacOS/MacIsland$$" >/dev/null 2>&1 || true

clean:
	rm -rf build dist

icon:
	python3 scripts/make_icon.py

# Apple Silicon (arm64) DMG + ZIP
dmg-arm64:
	ARCH=arm64 APP_NAME="Mac Island" ./build.sh
	APP_PATH="$(ARM_APP)" ARCH_LABEL=arm64 ARCH_DISPLAY="Apple Silicon" ./scripts/make_dmg.sh
	@set -e; \
	VERSION=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(ARM_APP)/Contents/Info.plist"); \
	ZIP="dist/MacIsland-$$VERSION-arm64.zip"; \
	TMP_DIR=$$(mktemp -d "$${TMPDIR:-/tmp}/mac-island-zip.XXXXXX"); \
	ZIP_TMP="$$TMP_DIR/archive.zip"; \
	trap 'status=$$?; trap - EXIT; set +e; rm -rf "$$TMP_DIR"; exit $$status' EXIT; \
	ditto -c -k --norsrc --keepParent "$(ARM_APP)" "$$ZIP_TMP"; \
	mv "$$ZIP_TMP" "$$ZIP"; \
	echo "✓ ZIP (Apple Silicon): $$ZIP"

# Intel (x86_64) DMG + ZIP, cross-compiled on Apple Silicon
dmg-intel:
	ARCH=x86_64 APP_NAME="Mac Island-Intel" ./build.sh
	APP_PATH="$(INTEL_APP)" ARCH_LABEL=x86_64 ARCH_DISPLAY="Intel" ./scripts/make_dmg.sh
	@set -e; \
	VERSION=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(INTEL_APP)/Contents/Info.plist"); \
	ZIP="dist/MacIsland-$$VERSION-x86_64.zip"; \
	STAGE=$$(mktemp -d "$${TMPDIR:-/tmp}/mac-island-zip.XXXXXX"); \
	ZIP_TMP="$$STAGE/archive.zip"; \
	cleanup() { status=$$?; trap - EXIT; set +e; rm -rf "$$STAGE"; exit $$status; }; \
	trap cleanup EXIT; \
	ditto "$(INTEL_APP)" "$$STAGE/Mac Island.app"; \
	ditto -c -k --norsrc --keepParent "$$STAGE/Mac Island.app" "$$ZIP_TMP"; \
	mv "$$ZIP_TMP" "$$ZIP"; \
	echo "✓ ZIP (Intel): $$ZIP"

# Both architectures
dmg: dmg-arm64 dmg-intel
	@set -e; \
	VERSION=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(ARM_APP)/Contents/Info.plist"); \
	ARM_DMG="dist/MacIsland-$$VERSION-arm64.dmg"; \
	INTEL_DMG="dist/MacIsland-$$VERSION-x86_64.dmg"; \
	ARM_ZIP="dist/MacIsland-$$VERSION-arm64.zip"; \
	INTEL_ZIP="dist/MacIsland-$$VERSION-x86_64.zip"; \
	CHECKSUM_TMP=".SHA256SUMS.$$$$"; \
	trap 'status=$$?; trap - EXIT; set +e; rm -f "$$CHECKSUM_TMP"; exit $$status' EXIT; \
	echo "✓ 双架构产物已生成："; \
	ls -lh "$$ARM_DMG" "$$INTEL_DMG" "$$ARM_ZIP" "$$INTEL_ZIP"; \
	unzip -tq "$$ARM_ZIP" >/dev/null; \
	unzip -tq "$$INTEL_ZIP" >/dev/null; \
	cd dist; \
	shasum -a 256 "MacIsland-$$VERSION-arm64.dmg" "MacIsland-$$VERSION-x86_64.dmg" \
		"MacIsland-$$VERSION-arm64.zip" "MacIsland-$$VERSION-x86_64.zip" > "$$CHECKSUM_TMP"; \
	mv "$$CHECKSUM_TMP" SHA256SUMS; \
	echo "✓ SHA256SUMS:"; \
	cat SHA256SUMS
