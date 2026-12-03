#!/usr/bin/env bash
set -euo pipefail

# Print the active Cloudflare Quick Tunnel URL from systemd logs.
SERVICE_NAME="${SERVICE_NAME:-cloudflared-tunnel.service}"

URL="$(journalctl -u "$SERVICE_NAME" -n 200 --no-pager \
  | grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' \
  | tail -n 1 || true)"

if [ -z "$URL" ]; then
  echo "No active trycloudflare.com URL found in journalctl for $SERVICE_NAME" >&2
  exit 1
fi

echo "$URL"
