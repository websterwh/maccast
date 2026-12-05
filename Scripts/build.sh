#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist/MacCast.app/Contents/{MacOS,Resources}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/MacCast.iconset"
swift Scripts/icon.swift "$tmp/MacCast.iconset"
iconutil -c icns "$tmp/MacCast.iconset" -o dist/MacCast.app/Contents/Resources/MacCast.icns
clang -fobjc-arc -target arm64-apple-macos14.0 -c Sources/VirtualDisplay.m -o "$tmp/VirtualDisplay.o"
swiftc -import-objc-header Sources/VirtualDisplay.h "$tmp/VirtualDisplay.o" -parse-as-library -target arm64-apple-macos14.0 Sources/MacCast.swift -o dist/MacCast.app/Contents/MacOS/MacCast
cp Info.plist dist/MacCast.app/Contents/Info.plist
plutil -lint dist/MacCast.app/Contents/Info.plist
codesign --force --sign - dist/MacCast.app
codesign --verify --strict dist/MacCast.app
