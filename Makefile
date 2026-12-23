CONFIG ?= release
APP := build/ScreenPrivacy.app
INSTALLED_APP := /Applications/ScreenPrivacy.app

.PHONY: run bundle install dmg release extension-zip test clean

run: install
	open "$(INSTALLED_APP)"

install:
	INSTALL_TO_APPLICATIONS=1 ./scripts/bundle.sh "$(CONFIG)"

bundle:
	./scripts/bundle.sh "$(CONFIG)"

dmg:
	chmod +x ./scripts/release.sh
	SKIP_NOTARIZE=1 ./scripts/release.sh

release:
	chmod +x ./scripts/release.sh
	./scripts/release.sh

extension-zip: bundle
	chmod +x ./scripts/package_extension.sh
	./scripts/package_extension.sh

test:
	swift build
	.build/debug/ScreenPrivacy --self-test
	node --check BrowserExtension/content.js
	node --check BrowserExtension/service-worker.js
	node --check BrowserExtension/popup.js
	node scripts/test_extension.mjs

clean:
	rm -rf .build build
