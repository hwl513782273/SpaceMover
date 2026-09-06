#!/bin/bash
# SpaceMover DMG 打包 — 命名: 15-SpaceMover-<版本>-universal.dmg
# 15 = 当前构建系统 macOS 15（=本 DMG 实际支持最低版本需按实际调整）
set -e
cd "$(dirname "$0")"
APP=SpaceMover
VER=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" build/$APP.app/Contents/Info.plist)
MACVER=$(/usr/libexec/PlistBuddy -c "Print LSMinimumSystemVersion" build/$APP.app/Contents/Info.plist | cut -d. -f1)
OUTDIR="../产物"
mkdir -p "$OUTDIR" staging
rm -rf staging/*
cp -R "build/$APP.app" staging/
ln -s /Applications staging/Applications
DMG="$OUTDIR/$MACVER-$APP-$VER-universal.dmg"
hdiutil create -volname "$APP $VER" -srcfolder staging -ov -format UDZO "$DMG"
echo "✅ DMG: $DMG"
