#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.blood/bin:$PATH"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/out/BloodCut.app"
MACOS="$APP/Contents/MacOS"
RESOURCES="$APP/Contents/Resources"

cd "$ROOT"
mkdir -p "$MACOS" "$RESOURCES"
cp "$ROOT/packaging/Info.plist" "$APP/Contents/Info.plist"

blood build bloodcut.main -o "$MACOS/BloodCut"
chmod 755 "$MACOS/BloodCut"

# Local hardened-runtime ad-hoc signing (no weak custom designated-requirement rule).
# Production release requires Apple Developer ID identity + notarization by owner.
SIGN_IDENTITY="${BLOODCUT_SIGN_IDENTITY:--}"
sign_args=(--force --options runtime)
if [ "$SIGN_IDENTITY" != "-" ]; then sign_args+=(--timestamp); fi
codesign "${sign_args[@]}" --entitlements "$ROOT/packaging/BloodCut.entitlements" --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
echo "ok: built and signed $APP (identity: $SIGN_IDENTITY)"
