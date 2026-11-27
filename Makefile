.PHONY: build test install uninstall

build:
	swift build -c release

test:
	swift run checks

install: build
	.build/release/screenslate install

uninstall:
	.build/release/screenslate uninstall || "$$HOME/.local/bin/screenslate" uninstall
