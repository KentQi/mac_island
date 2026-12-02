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
	-@pkill -f 'Contents/MacOS/MacIsland' >/dev/null 2>&1 || true

clean:
	rm -rf build dist

icon:
	python3 scripts/make_icon.py

# Apple Silicon (arm64) DMG + ZIP
dmg-arm64:
	ARCH=arm64 APP_NAME="Mac Island" ./build.sh
	APP_PATH="$(ARM_APP)" ARCH_LABEL=arm64 ARCH_DISPLAY="Apple Silicon" ./scripts/make_dmg.sh
	@set -e; VERSION=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(ARM_APP)/Contents/Info.plist"); \
	ditto -c -k --norsrc --keepParent "$(ARM_APP)" "dist/MacIsland-$$VERSION-arm64.zip"; \
	echo "✓ ZIP (Apple Silicon): dist/MacIsland-$$VERSION-arm64.zip"

# Intel (x86_64) DMG + ZIP, cross-compiled on Apple Silicon
dmg-intel:
	ARCH=x86_64 APP_NAME="Mac Island-Intel" ./build.sh
	APP_PATH="$(INTEL_APP)" ARCH_LABEL=x86_64 ARCH_DISPLAY="Intel" ./scripts/make_dmg.sh
	@set -e; VERSION=$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(INTEL_APP)/Contents/Info.plist"); \
	STAGE=$$(mktemp -d "$${TMPDIR:-/tmp}/mac-island-zip.XXXXXX"); \
	ditto "$(INTEL_APP)" "$$STAGE/Mac Island.app"; \
	ditto -c -k --norsrc --keepParent "$$STAGE/Mac Island.app" "dist/MacIsland-$$VERSION-x86_64.zip"; \
	rm -rf "$$STAGE"; \
	echo "✓ ZIP (Intel): dist/MacIsland-$$VERSION-x86_64.zip"

# Both architectures
dmg: dmg-arm64 dmg-intel
	@echo "✓ 双架构产物已生成："
	@ls -lh dist/MacIsland-*.dmg dist/MacIsland-*.zip
	@cd dist && shasum -a 256 MacIsland-*.dmg MacIsland-*.zip > SHA256SUMS && echo "✓ SHA256SUMS:" && cat SHA256SUMS
