#!/bin/bash
# PadBridge.app 번들을 build/ 아래에 만든다. (Command Line Tools의 swiftc만 사용)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/PadBridge.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/PadBridge" Sources/*.swift
cp Info.plist "$APP/Contents/Info.plist"

# 권한(손쉬운 사용)이 빌드마다 달라지지 않도록 고정 식별자로 임시(ad-hoc) 서명
codesign --force --sign - --identifier local.padbridge.app "$APP"
echo "빌드 완료: $APP"
