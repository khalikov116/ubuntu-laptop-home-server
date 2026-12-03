#!/usr/bin/env bash
set -euo pipefail

# Automatically turn off laptop screen backlight in headless CLI mode when the lid is closed,
# and restore brightness when opened. Supports overriding LID_FILE / BL_DIR via env vars.
LID_FILE="${LID_FILE:-$(ls /proc/acpi/button/lid/*/state 2>/dev/null | head -n 1 || true)}"
BL_DIR="${BL_DIR:-$(ls -d /sys/class/backlight/* 2>/dev/null | head -n 1 || true)}"
SAVED_BRIGHTNESS="${DEFAULT_BRIGHTNESS:-20000}"
LAST_STATE=""

while true; do
  if [ -n "$LID_FILE" ] && [ -n "$BL_DIR" ] && [ -r "$LID_FILE" ] && [ -w "$BL_DIR/brightness" ]; then
    if grep -q "closed" "$LID_FILE"; then
      CUR_STATE="closed"
    else
      CUR_STATE="open"
    fi

    if [ "$CUR_STATE" != "$LAST_STATE" ]; then
      if [ "$CUR_STATE" = "closed" ]; then
        CUR_BR="$(cat "$BL_DIR/brightness" 2>/dev/null || echo "$SAVED_BRIGHTNESS")"
        if [ "${CUR_BR:-0}" -gt 0 ]; then
          SAVED_BRIGHTNESS="$CUR_BR"
        fi
        echo 0 > "$BL_DIR/brightness"
        [ -w "$BL_DIR/bl_power" ] && echo 4 > "$BL_DIR/bl_power" || true
      else
        [ -w "$BL_DIR/bl_power" ] && echo 0 > "$BL_DIR/bl_power" || true
        echo "$SAVED_BRIGHTNESS" > "$BL_DIR/brightness"
      fi
      LAST_STATE="$CUR_STATE"
    fi
  fi
  sleep 2
done
