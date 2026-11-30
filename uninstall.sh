#!/usr/bin/env bash
# Stop and remove t3-watchdog. Does not touch T3 Code itself.
set -euo pipefail

unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

systemctl --user disable --now t3-watchdog.timer 2>/dev/null || true
rm -f "$unit_dir/t3-watchdog.service" "$unit_dir/t3-watchdog.timer" "$HOME/.local/bin/t3-watchdog"
systemctl --user daemon-reload
rm -rf "${XDG_STATE_HOME:-$HOME/.local/state}/t3-watchdog"
echo "t3-watchdog removed."
