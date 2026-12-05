#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist/MacCast.app/Contents/{MacOS,Resources}
cp -R ThirdPartyLicenses dist/MacCast.app/Contents/Resources/
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/MacCast.iconset"
swift Scripts/icon.swift "$tmp/MacCast.iconset"
iconutil -c icns "$tmp/MacCast.iconset" -o dist/MacCast.app/Contents/Resources/MacCast.icns
clang -fobjc-arc -target arm64-apple-macos14.0 -c Sources/VirtualDisplay.m -o "$tmp/VirtualDisplay.o"
swiftc -import-objc-header Sources/VirtualDisplay.h "$tmp/VirtualDisplay.o" -parse-as-library -target arm64-apple-macos14.0 Sources/*.swift -o dist/MacCast.app/Contents/MacOS/MacCast
cp Info.plist dist/MacCast.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${MACCAST_BUILD_NUMBER:-2}" dist/MacCast.app/Contents/Info.plist
plutil -lint dist/MacCast.app/Contents/Info.plist
GOBIN="$PWD/dist/MacCast.app/Contents/MacOS" GOOS=darwin GOARCH=arm64 go install github.com/vishen/go-chromecast@17b10a3630ac3fa8c04530a23ad8bd3637098610
GOBIN="$PWD/dist/MacCast.app/Contents/MacOS" GOOS=darwin GOARCH=arm64 go install github.com/AlexxIT/go2rtc@v1.9.14
(cd Transport && GOOS=darwin GOARCH=arm64 go build -trimpath -o ../dist/MacCast.app/Contents/MacOS/MacCastTransport .)
identity="${MACCAST_SIGNING_IDENTITY:--}"
for executable in go-chromecast go2rtc MacCastTransport; do
  codesign --force --sign "$identity" "dist/MacCast.app/Contents/MacOS/$executable"
done
codesign --force --sign "$identity" dist/MacCast.app
codesign --verify --strict dist/MacCast.app
