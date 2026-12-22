SWIFTC ?= swiftc
FLAGS = -O -swift-version 5 -target $(shell uname -m)-apple-macos13.0
APP = build/Blackout.app

build/blackout: main.swift
	@mkdir -p build
	$(SWIFTC) $(FLAGS) main.swift -o $@

app: build/blackout
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS"
	cp build/blackout "$(APP)/Contents/MacOS/blackout"
	printf '%s\n' \
	  '<?xml version="1.0" encoding="UTF-8"?>' \
	  '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	  '<plist version="1.0"><dict>' \
	  '<key>CFBundleExecutable</key><string>blackout</string>' \
	  '<key>CFBundleIdentifier</key><string>local.blackout</string>' \
	  '<key>CFBundleName</key><string>Blackout</string>' \
	  '<key>CFBundlePackageType</key><string>APPL</string>' \
	  '<key>CFBundleShortVersionString</key><string>1.0</string>' \
	  '<key>LSUIElement</key><true/>' \
	  '</dict></plist>' > "$(APP)/Contents/Info.plist"
	codesign --force --sign - "$(APP)"

run: app
	-pkill -x curtain
	-pkill -x display-switch
	-pkill -x blackout
	open "$(APP)"

clean:
	rm -rf build

.PHONY: app run clean
