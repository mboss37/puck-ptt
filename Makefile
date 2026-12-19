APP_NAME := PuckPTT
BUNDLE := $(APP_NAME).app
BINARY := puck-ptt
SRC := $(wildcard Sources/*.swift)
UNIT_SRC := Sources/AgentRoster.swift Tests/main.swift
UNIT_BIN := .build/unit-tests
PLIST := Resources/Info.plist
DMG := $(APP_NAME).dmg
STAGE := dmg-stage
SIGN_ID ?= -
TARGET := -target arm64-apple-macos14.2
FRAMEWORKS := -framework AppKit -framework CoreBluetooth -framework CoreAudio -framework ApplicationServices

.PHONY: all build app dmg test unit handshake clean

all: app

build: $(SRC)
	swiftc -O $(TARGET) $(SRC) -o $(BINARY) $(FRAMEWORKS)

app: $(SRC) $(PLIST)
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/Contents/MacOS
	cp $(PLIST) $(BUNDLE)/Contents/Info.plist
	swiftc -O $(TARGET) $(SRC) -o $(BUNDLE)/Contents/MacOS/$(APP_NAME) $(FRAMEWORKS)
	cp $(BUNDLE)/Contents/MacOS/$(APP_NAME) $(BINARY)
	codesign --force --deep --sign "$(SIGN_ID)" $(BUNDLE)

dmg: app
	rm -rf $(STAGE) $(DMG)
	mkdir -p $(STAGE)
	cp -R $(BUNDLE) $(STAGE)/
	ln -s /Applications $(STAGE)/Applications
	hdiutil create -volname "$(APP_NAME)" -srcfolder $(STAGE) -ov -format UDZO $(DMG)
	rm -rf $(STAGE)

test: unit
	scripts/check-backlog.sh

unit:
	mkdir -p .build
	swiftc $(UNIT_SRC) -o $(UNIT_BIN)
	./$(UNIT_BIN)

handshake: build
	./$(BINARY) --test

clean:
	rm -rf $(BINARY) $(BUNDLE) $(DMG) $(STAGE) .build
