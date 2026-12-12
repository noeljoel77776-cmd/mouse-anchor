APP        := MouseAnchor
BUNDLE     := build/$(APP).app
CONTENTS   := $(BUNDLE)/Contents
PRODUCTS   := .build/apple/Products/Release

# Override with your Developer ID, e.g.
#   make bundle SIGN_ID="Developer ID Application: Your Name (TEAMID)"
# Ad-hoc ("-") works but see the README: TCC will forget your Input Monitoring
# grant on every rebuild.
SIGN_ID    ?= -

.PHONY: all run debug release bundle install clean

all: bundle

## Run from source. Note: launch-at-login will be unavailable (no bundle).
run:
	swift run

debug:
	swift build

## Universal binary — Apple silicon and Intel.
release:
	swift build -c release --arch arm64 --arch x86_64

bundle: release
	rm -rf $(BUNDLE)
	mkdir -p $(CONTENTS)/MacOS $(CONTENTS)/Resources
	cp $(PRODUCTS)/$(APP) $(CONTENTS)/MacOS/$(APP)
	cp Resources/Info.plist $(CONTENTS)/Info.plist
	@if [ -f Resources/AppIcon.icns ]; then \
		cp Resources/AppIcon.icns $(CONTENTS)/Resources/; \
		/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" $(CONTENTS)/Info.plist 2>/dev/null || true; \
	fi
	printf 'APPL????' > $(CONTENTS)/PkgInfo
	codesign --force --options runtime --timestamp \
		--sign "$(SIGN_ID)" $(BUNDLE)
	@echo "Built $(BUNDLE)"
	@codesign -dv $(BUNDLE) 2>&1 | sed 's/^/  /'

## Copy into /Applications. A stable path matters for TCC and for SMAppService.
install: bundle
	rm -rf /Applications/$(APP).app
	cp -R $(BUNDLE) /Applications/
	@echo "Installed to /Applications/$(APP).app"

clean:
	rm -rf .build build
