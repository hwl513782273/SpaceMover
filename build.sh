#!/bin/bash
# SpaceMover 构建脚本 — swiftc universal（arm64 + x86_64），ad-hoc 签名
set -e
cd "$(dirname "$0")"
APP=SpaceMover
BUILD=build
rm -rf "$BUILD"
mkdir -p "$BUILD/arm64" "$BUILD/x86_64" "$BUILD/$APP.app/Contents/MacOS" "$BUILD/$APP.app/Contents/Resources"
cp Resources/Info.plist "$BUILD/$APP.app/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$BUILD/$APP.app/Contents/Resources/"
[ -f Resources/AboutIcon.png ] && cp Resources/AboutIcon.png "$BUILD/$APP.app/Contents/Resources/"
swiftc -O -target arm64-apple-macosx12.0 \
  -framework SwiftUI -framework AppKit \
  -lsqlite3 \
  -o "$BUILD/arm64/$APP" Sources/*.swift
swiftc -O -target x86_64-apple-macosx12.0 \
  -framework SwiftUI -framework AppKit \
  -lsqlite3 \
  -o "$BUILD/x86_64/$APP" Sources/*.swift
lipo -create "$BUILD/arm64/$APP" "$BUILD/x86_64/$APP" -output "$BUILD/$APP.app/Contents/MacOS/$APP"
codesign --force --deep --sign - "$BUILD/$APP.app"
file "$BUILD/$APP.app/Contents/MacOS/$APP"
echo "✅ 构建完成: $BUILD/$APP.app"
