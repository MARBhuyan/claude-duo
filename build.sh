#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
APP=build/ClaudeDuo.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp LICENSE NOTICE "$APP/Contents/Resources/"
xcrun swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos13.0" Sources/*.swift -o "$APP/Contents/MacOS/ClaudeDuo"
xcrun swift Scripts/GenerateIcon.swift "$APP/Contents/Resources/ClaudeDuo.icns"
# Optional signing identity, supplied by the developer. No private keys or passwords are packaged.
if [[ -n "${DUO_SIGNING_IDENTITY:-}" && "${1:-}" != "--adhoc" ]]; then
  SIGN_ARGS=(--force --sign "$DUO_SIGNING_IDENTITY")
  if [[ -n "${DUO_SIGNING_KEYCHAIN:-}" ]]; then SIGN_ARGS+=(--keychain "$DUO_SIGNING_KEYCHAIN"); fi
  codesign "${SIGN_ARGS[@]}" "$APP"
else
  codesign --force --sign - "$APP"
fi
echo "Built $APP"
