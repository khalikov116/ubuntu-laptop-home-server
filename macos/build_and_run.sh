#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="$DIR/LaptopLLMBar.app"
BIN="$APP/Contents/MacOS/LaptopLLMBar"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$DIR/Info.plist" "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 \
  -framework AppKit \
  -framework SwiftUI \
  "$DIR/LaptopLLMBar.swift" \
  -o "$BIN"

codesign --force --deep --sign - "$APP"

PLIST="$HOME/Library/LaunchAgents/com.homelab.laptopllmbar.plist"
if [ -f "$PLIST" ]; then
  launchctl kickstart -k "gui/$(id -u)/com.homelab.laptopllmbar" 2>/dev/null || {
    pkill -x LaptopLLMBar 2>/dev/null || true
    sleep 0.4
    open "$APP"
  }
else
  pkill -x LaptopLLMBar 2>/dev/null || true
  sleep 0.4
  open "$APP"
fi
echo "Launched: $APP"
