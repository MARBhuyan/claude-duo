#!/bin/bash
set -euo pipefail
DATA="$HOME/Library/Application Support/ClaudeDuo"
APP="$HOME/Applications/ClaudeDuo.app"
BIN="$APP/Contents/MacOS/ClaudeDuo"
if [[ -x "$BIN" ]]; then
  "$BIN" --check-desktops-closed
  "$BIN" --restore-claude-menu-bar
elif [[ -f "$DATA/menu-bar-preferences.json" ]]; then
  echo 'Reinstall Claude Duo to restore its managed Claude menu-bar preference before uninstalling.' >&2
  exit 1
fi
pkill -x ClaudeDuo 2>/dev/null || true
rm -rf "$APP"
if [[ "${1:-}" == --purge ]]; then rm -rf "$DATA"; fi
printf 'Claude Duo removed. Claude’s prior menu bar preference was restored; restart Claude to apply it.\n'
printf 'Saved data is retained unless --purge was supplied. Data from older installs is retained.\n'
