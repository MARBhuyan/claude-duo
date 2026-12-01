#!/bin/bash
# Build/install Claude Duo. Migrate the legacy switcher without changing Claude's login.
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname)" == Darwin ]] || { echo 'Claude Duo requires macOS.' >&2; exit 1; }
bash ./build.sh
LEGACY_APP="$HOME/Applications/ClaudeSwitcher.app"
APP="$HOME/Applications/ClaudeDuo.app"
DATA="$HOME/Library/Application Support/ClaudeDuo"
# The migration script checks legacy helper locks; older upstream binaries have no check flag.
build/ClaudeDuo.app/Contents/MacOS/ClaudeDuo --check-desktops-closed
# Stage and verify the new app before anything installed is touched.
STAGE="$HOME/Applications/ClaudeDuo-installing.app"
mkdir -p "$HOME/Applications"
rm -rf "$STAGE"
ditto build/ClaudeDuo.app "$STAGE"
verify_app() {
  codesign --verify --deep --strict "$1" &&
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist")" == "dev.marb.claudeduo" ]] &&
    [[ -x "$1/Contents/MacOS/ClaudeDuo" ]]
}
if ! verify_app "$STAGE"; then
  rm -rf "$STAGE"
  echo "The new Claude Duo build failed verification. Nothing was changed." >&2
  exit 1
fi
pkill -x ClaudeSwitcher 2>/dev/null || true
pkill -x ClaudeDuo 2>/dev/null || true
sleep 1
python3 Scripts/migrate.py "$HOME/Library/Application Support/ClaudeSwitcher" "$DATA"
mkdir -p "$DATA/app-backups"
for OLD in "$APP" "$LEGACY_APP"; do
  if [[ -d "$OLD" ]]; then
    ditto -c -k --keepParent "$OLD" "$DATA/app-backups/$(basename "$OLD")-$(date +%Y%m%d-%H%M%S).zip"
  fi
done
# Swap: keep the previous app aside until the new one is in place and verified; put it back on any failure.
PREV="$DATA/app-swap/ClaudeDuo.app"
mkdir -p "$DATA/app-swap"
rm -rf "$PREV"
[[ -d "$APP" ]] && mv "$APP" "$PREV"
if mv "$STAGE" "$APP" && verify_app "$APP"; then
  rm -rf "$PREV"
else
  rm -rf "$APP"
  if [[ -d "$PREV" ]]; then mv "$PREV" "$APP"; open "$APP"; echo "Install failed. Your previous Claude Duo was restored." >&2
  else echo "Install failed. A copy of the previous app is in $DATA/app-backups." >&2; fi
  rm -rf "$STAGE"
  exit 1
fi
# The prior app is also archived as a ZIP, and its original account data is retained.
rm -rf "$LEGACY_APP"
open "$APP"
cat <<'MSG'
Claude Duo by Marb Dev is installed. Website: https://marb.dev/
Your previous accounts and settings are retained; separate desktops stays in its previous mode.
The new app identity may need access permissions again. Set Launch at login in its settings if wanted.
Hide Claude’s menu bar icon defaults on. Its preference takes effect the next time Claude opens;
Settings includes a Restart Claude button, which asks before interrupting any tasks.
MSG
