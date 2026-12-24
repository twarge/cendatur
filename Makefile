# Cendatur — everything builds through xcodebuild into Xcode's own
# DerivedData (the same product ⌘R makes; no side copies).
#
#   make          build the app (Release) and print the product's path
#   make test     run the unit tests
#   make ios      build the iPhone and iPad app for the simulator
#   make probe    build + run the driver bring-up tool against the scanner
#                 (needs the scanner free — quit Cendatur first)
#   make screenshots  retake the README's screenshots, light and dark, into
#                 docs/screenshots (the Mac's take the screen for a minute)
#   make clean    xcodebuild clean

PROJECT := Cendatur.xcodeproj
# One target for the Mac, iPhone and iPad: the destination says which.
MAC := -destination "platform=macOS"
IOS := -destination "generic/platform=iOS Simulator"

.PHONY: all app test ios probe screenshots clean

all: app

app:
	set -o pipefail; xcodebuild -project $(PROJECT) -scheme Cendatur $(MAC) \
		-configuration Release build 2>&1 | grep -E "^\*\*|error:"
	@echo "App: $$(xcodebuild -project $(PROJECT) -scheme Cendatur $(MAC) \
		-configuration Release -showBuildSettings 2>/dev/null \
		| awk '/ BUILT_PRODUCTS_DIR =/{print $$3}')/Cendatur.app"

# Optimized, as flattening a photo is a hundred times slower without.
test:
	xcodebuild -project $(PROJECT) -scheme Cendatur $(MAC) test \
		SWIFT_OPTIMIZATION_LEVEL=-O

ios:
	set -o pipefail; xcodebuild -project $(PROJECT) -scheme Cendatur $(IOS) \
		build 2>&1 \
		| grep -E "^\*\*|error:"

probe:
	set -o pipefail; xcodebuild -project $(PROJECT) -scheme DriverProbe \
		-configuration Release build 2>&1 | grep -E "^\*\*|error:"
	"$$(xcodebuild -project $(PROJECT) -scheme DriverProbe \
		-configuration Release -showBuildSettings 2>/dev/null \
		| awk '/ BUILT_PRODUCTS_DIR =/{print $$3}')/DriverProbe"

screenshots:
	scripts/screenshots.sh --install

clean:
	xcodebuild -project $(PROJECT) -scheme Cendatur $(MAC) clean
	xcodebuild -project $(PROJECT) -scheme DriverProbe clean
	xcodebuild -project $(PROJECT) -scheme Cendatur $(IOS) clean
