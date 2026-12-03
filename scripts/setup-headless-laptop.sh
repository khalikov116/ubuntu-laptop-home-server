#!/usr/bin/env bash
set -euo pipefail

# Run this script directly on the Ubuntu laptop to prepare it for 24/7 headless server use.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "1/4 Installing base packages..."
sudo apt update
sudo apt install -y openssh-server curl git sqlite3 python3 python3-venv lm-sensors tlp

echo "2/4 Installing uv and cloudflared for user $USER..."
if ! command -v uv >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/uv" ]; then
  curl -LsSf https://astral.sh/uv/install.sh | sh
fi
mkdir -p "$HOME/.local/bin"
if [ ! -x "$HOME/.local/bin/cloudflared" ]; then
  curl -fL https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 \
    -o "$HOME/.local/bin/cloudflared"
  chmod +x "$HOME/.local/bin/cloudflared"
fi

echo "3/4 Configuring closed-lid operation and masking sleep targets..."
sudo mkdir -p /etc/systemd/logind.conf.d
sudo cp "$REPO_ROOT/configs/laptop-server-lid.conf" /etc/systemd/logind.conf.d/laptop-server-lid.conf
sudo systemctl restart systemd-logind
sudo systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target

echo "4/4 Optional: switching default boot target to headless CLI (multi-user.target)..."
read -r -p "Disable GUI on boot to save RAM? [y/N]: " DISABLE_GUI
if [[ "${DISABLE_GUI:-N}" =~ ^[Yy]$ ]]; then
  sudo systemctl set-default multi-user.target
  sudo systemctl stop gdm 2>/dev/null || true
fi

echo "✅ Laptop base setup complete."
echo "Next: install Tailscale if needed (curl -fsSL https://tailscale.com/install.sh | sh) and configure systemd units from systemd/."
