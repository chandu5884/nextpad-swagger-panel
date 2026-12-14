#!/bin/bash
# Runs every test against the built plugin. Needs Node 18+, Python 3 and Xcode.
# Usage: tests/run.sh [folder to save screenshots in]
set -e
cd "$(dirname "$0")/.."
./build.sh
node --test tests/spec-tools.test.js

# A real app bundle, so that macOS applies the same network rules as in Nextpad++.
APP=build/tests/Host.app/Contents
mkdir -p "$APP/MacOS"
clang++ -std=c++17 -fobjc-arc -mmacosx-version-min=11.0 -Iinclude -framework Cocoa -framework WebKit tests/host.mm -o "$APP/MacOS/Host"
cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.swagger-panel.host</string>
<key>CFBundleExecutable</key><string>Host</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>11.0</string>
</dict></plist>
PLIST
codesign --force -s - build/tests/Host.app

python3 tests/server.py > build/tests/server.log & SERVER=$!
trap 'kill $SERVER' EXIT
sleep 1
WORK=$(mktemp -d)/work
"$PWD/$APP/MacOS/Host" "$PWD/build/NppSwaggerPanel/NppSwaggerPanel.dylib" "$PWD/tests/fixtures" "$WORK" "$@"
