.PHONY: page-push build ipa chrome clean help

PROJECT       = LoopCtrl.xcodeproj
SCHEME        = LoopCtrl
DERIVED_DATA  = build
BUILD_DIR     = $(DERIVED_DATA)/Build/Products/Debug-iphoneos
APP           = LoopCtrl.app
IPA           = LoopCtrl.ipa
XCTEST_BUNDLE = LoopCtrlUITests.xctest

# `make ipa UNSIGNED=1` builds without Xcode signing and signs ad-hoc instead,
# for a team with no registered device (Xcode can't make a profile) or for
# release packages that SideStore / Scripts/sign-ipa.sh re-sign anyway. The
# bundle prefix drops the team suffix Local.xcconfig adds.
ifdef UNSIGNED
XCODE_SIGNING = CODE_SIGNING_ALLOWED=NO LOOPCTRL_BUNDLE_PREFIX=top.ebato
else
XCODE_SIGNING = -allowProvisioningUpdates
endif

# Extra settings handed to xcodebuild, for version stamping from CI without
# editing project.yml:
#   make ipa UNSIGNED=1 EXTRA_BUILD_SETTINGS="MARKETING_VERSION=0.1.0 CURRENT_PROJECT_VERSION=42"
EXTRA_BUILD_SETTINGS ?=

# ──────────────────────────────────────────────
# One app, one package
# ──────────────────────────────────────────────
# A fresh clone has neither the project (gitignored) nor the signing config
# (per developer). Both are produced on demand, so `git clone` → `make ipa`
# works with nothing else set up.
Config/Local.xcconfig:
	@./Scripts/setup-signing.sh

$(PROJECT)/project.pbxproj: project.yml Config/Signing.xcconfig Config/Local.xcconfig
	@command -v xcodegen >/dev/null || { echo "❌ xcodegen not found — brew install xcodegen"; exit 1; }
	xcodegen generate --quiet

build: Frameworks/IDevice.xcframework $(PROJECT)/project.pbxproj chrome
	@# Stamp BEFORE xcodebuild, not inside it. As an Xcode pre-build phase the
	@# generated file is written after the Swift compile has already read it, so
	@# the binary ships the PREVIOUS stamp — exactly the "is my change deployed?"
	@# ambiguity this is meant to remove.
	@./Scripts/stamp-build.sh
	xcodebuild build \
		-project $(PROJECT) \
		-derivedDataPath $(DERIVED_DATA) \
		-scheme $(SCHEME) \
		-destination "generic/platform=iOS" \
		$(XCODE_SIGNING) \
		ARCHS=arm64 \
		$(EXTRA_BUILD_SETTINGS)

# The runner is not a separate app: LoopCtrlUITests.xctest rides in PlugIns/ and
# InProcessRunner dlopens XCTest after the DDI mount. One target, one bundle id,
# one IPA.
ipa: build
	@set -e; \
	APP="$(BUILD_DIR)/$(APP)"; \
	find "$$APP" -name "*.dSYM" -exec rm -rf {} + 2>/dev/null || true; \
	rm -f "$$APP/__preview.dylib"; \
	APP_ID="$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$$APP/Info.plist")"; \
	/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $$APP_ID" "$$APP/PlugIns/$(XCTEST_BUNDLE)/Info.plist"; \
	AUTH="$$(codesign -dvv "$$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"; \
	if [ -n "$(UNSIGNED)" ]; then AUTH="-"; fi; \
	if [ -z "$$AUTH" ]; then echo "🔴 could not read signing identity from $$APP"; exit 1; fi; \
	SHA="$$(security find-identity -v -p codesigning 2>/dev/null | grep -F "$$AUTH" | head -1 | awk '{print $$2}')"; \
	IDENT="$${SHA:-$$AUTH}"; if [ "$$AUTH" = "-" ]; then IDENT="-"; fi; \
	for dylib in "$$APP/"*.dylib; do [ -f "$$dylib" ] && codesign --force --sign "$$IDENT" "$$dylib"; done; \
	codesign --force --sign "$$IDENT" "$$APP/PlugIns/$(XCTEST_BUNDLE)"; \
	for ext in "$$APP/PlugIns/"*.appex; do [ -d "$$ext" ] && codesign --force --sign "$$IDENT" --preserve-metadata=entitlements "$$ext"; done; \
	codesign --force --sign "$$IDENT" --preserve-metadata=entitlements "$$APP"; \
	codesign --verify --deep --strict "$$APP"
	rm -rf "$(BUILD_DIR)/Payload"
	mkdir -p "$(BUILD_DIR)/Payload"
	cp -R "$(BUILD_DIR)/$(APP)" "$(BUILD_DIR)/Payload/"
	cd "$(BUILD_DIR)" && zip -qr "$(IPA)" Payload/
	mv "$(BUILD_DIR)/$(IPA)" ./
	rm -rf "$(BUILD_DIR)/Payload"
	@echo "✅ $(IPA)"

# ──────────────────────────────────────────────
# The control page without reinstalling (docs/remote-control.md, "Page
# updates"): sign it, then push it to a paired phone. HOST is what
# Scripts/loopctrl_rpc.py takes: host:port, or a relay's public address.
page-push:
	@test -n "$(HOST)" || { echo "usage: make page-push HOST=<host:port or https://…/d/<slug>/>"; exit 2; }
	@set -e; OUT="$$(mktemp -t loopctrl-page)"; trap 'rm -f "$$OUT"' EXIT; \
	swift Scripts/page-update.swift "$$OUT"; \
	python3 Scripts/loopctrl_rpc.py --host "$(HOST)" call page_update @"$$OUT"

# Device Hub chrome renders for /remote. Xcode ships the source PDFs; the
# derived PNGs are gitignored, so this is a no-op warning without Xcode.
chrome:
	@./Scripts/build-device-chrome.sh

# ──────────────────────────────────────────────
clean:
	rm -rf $(DERIVED_DATA)
	rm -f $(IPA) LoopCtrl.ipa
	@echo "✅ Cleaned"

help:
	@echo "LoopCtrl Build System"
	@echo ""
	@echo "  make ipa     Build + package $(IPA) (the only app)"
	@echo "  make ipa UNSIGNED=1   Same, ad-hoc signed (no team/device needed)"
	@echo "  make build   Build the app without packaging"
	@echo "  Scripts/package-release.sh   Strip profiles/team ids into release/"
	@echo "  make clean   Remove build artifacts"

# The idevice xcframework is built from source with Patches/idevice applied
# (see Scripts/build-idevice.sh), not vendored. Built on demand so a fresh
# clone builds. Phony so the script runs every build: it is a no-op when the
# pinned version and patches are already built, and rebuilds after a change.
.PHONY: Frameworks/IDevice.xcframework
Frameworks/IDevice.xcframework:
	@bash Scripts/build-idevice.sh
