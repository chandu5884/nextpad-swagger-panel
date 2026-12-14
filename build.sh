#!/bin/bash
# Builds NppSwaggerPanel.dylib (universal) and packages it as a zip.
set -e
cd "$(dirname "$0")"
VERSION=$(sed -n 's/^project(NppSwaggerPanel VERSION \([0-9.]*\).*/\1/p' CMakeLists.txt)
mkdir -p build/NppSwaggerPanel
clang++ -std=c++17 -O2 -Wall -fobjc-arc -fvisibility=hidden -dynamiclib \
  -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 \
  -Iinclude -framework Cocoa -framework WebKit \
  -DSWAGGER_PANEL_VERSION_STR="\"$VERSION\"" \
  -Wl,-current_version,"$VERSION" \
  src/NppSwaggerPanel.mm -o build/NppSwaggerPanel/NppSwaggerPanel.dylib
rm -rf build/NppSwaggerPanel/resources && cp -R resources build/NppSwaggerPanel/resources
(cd build && rm -f NppSwaggerPanel.zip && zip -qrX NppSwaggerPanel.zip NppSwaggerPanel -x '*.DS_Store')
echo "Built build/NppSwaggerPanel.zip ($VERSION)"
