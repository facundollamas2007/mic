#!/bin/bash
# Installs or updates the service on the computer at home. Needs MIC_SERVER_SSH in Scripts/local.env, and its settings in
# ~/.config/mic/server.env on that computer (see Server/src/mic_server/config.py).
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/local.env
app=.local/share/mic/app
ssh "$MIC_SERVER_SSH" "mkdir -p -m 700 ~/.local/share/mic && mkdir -p ~/$app ~/.config/systemd/user ~/.config/mic && test -s ~/.config/mic/server.env"
rsync -a --delete --exclude .venv --exclude __pycache__ --exclude '.*_cache' --exclude tests Server/ "$MIC_SERVER_SSH:$app/"
ssh "$MIC_SERVER_SSH" bash -s <<'REMOTE'
set -euo pipefail
cd ~/.local/share/mic/app
uv sync --quiet --frozen --no-dev --extra models --python 3.13
cp deploy/mic-*.service deploy/mic-*.timer ~/.config/systemd/user/
systemctl --user daemon-reload
systemctl --user enable --quiet --now mic-work.timer
systemctl --user enable --quiet mic-server.service
systemctl --user restart mic-server.service
if [ -s ~/.config/mic/tunnel.env ]; then
  systemctl --user enable --quiet mic-tunnel.service
  systemctl --user restart mic-tunnel.service
fi
sleep 2
systemctl --user is-active mic-server.service mic-work.timer
REMOTE
