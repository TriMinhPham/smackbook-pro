APP_NAME = SmackBook Pro
BINARY = SmackBookPro
BUNDLE = $(APP_NAME).app
SOURCE = Sources/SmackBookPro.swift
FRAMEWORKS = -framework Cocoa -framework AVFoundation -framework IOKit -framework CoreGraphics

.PHONY: build clean install run

build:
	@mkdir -p "$(BUNDLE)/Contents/MacOS" "$(BUNDLE)/Contents/Resources"
	@cp Info.plist "$(BUNDLE)/Contents/"
	swiftc $(SOURCE) -o "$(BUNDLE)/Contents/MacOS/$(BINARY)" $(FRAMEWORKS)
	@echo "Built $(BUNDLE)"

clean:
	rm -rf "$(BUNDLE)"

install: build
	cp -r "$(BUNDLE)" /Applications/
	@echo "Installed to /Applications/$(BUNDLE)"

run: build
	open "$(BUNDLE)"
