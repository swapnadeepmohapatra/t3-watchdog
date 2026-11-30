#!/usr/bin/env bash
# Install t3-watchdog for the current user and start it.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
bin_dir="$HOME/.local/bin"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

install -Dm755 "$here/bin/t3-watchdog"         "$bin_dir/t3-watchdog"
install -Dm644 "$here/systemd/t3-watchdog.service" "$unit_dir/t3-watchdog.service"
install -Dm644 "$here/systemd/t3-watchdog.timer"   "$unit_dir/t3-watchdog.timer"

systemctl --user daemon-reload
systemctl --user enable t3-watchdog.timer

if systemctl --user is-active --quiet graphical-session.target; then
  systemctl --user restart t3-watchdog.timer
  echo "t3-watchdog installed and running."
else
  echo "t3-watchdog installed. graphical-session.target is not active, so the timer"
  echo "will start at your next graphical login (see README: 'No graphical-session.target')."
fi

case ":$PATH:" in *":$bin_dir:"*) ;; *) echo "Note: $bin_dir is not on your PATH." ;; esac
"$bin_dir/t3-watchdog" status || true
