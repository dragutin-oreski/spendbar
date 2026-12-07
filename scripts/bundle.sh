#!/bin/zsh
# Builds SpendBar, wraps it in a minimal .app (so LSUIElement applies) with the widget inside, and signs it.
#
#   scripts/bundle.sh [debug|release]
#
# Signing: with the "SpendBar Dev" identity from scripts/make-signing-identity.sh (or the one named in
# SPENDBAR_SIGN_IDENTITY) if it is in your keychain, ad-hoc otherwise. The CLI is signed too, so its
# identity stays the same across rebuilds.
# SPENDBAR_BUNDLE_ID changes the app's bundle id (default com.datasurfers.SpendBar); the widget gets
# "<id>.Widget" and the CLI "<id>.cli".
# INSTALL_TO=/Applications also copies the app there and registers the widget.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-debug}"
IDENTITY="${SPENDBAR_SIGN_IDENTITY:-SpendBar Dev}"
APP_ID="${SPENDBAR_BUNDLE_ID:-com.datasurfers.SpendBar}"
WIDGET_ID="$APP_ID.Widget"
if [ -n "${SPENDBAR_BUNDLE_ID:-}" ]; then CLI_ID="$APP_ID.cli"; else CLI_ID="com.datasurfers.spendbar-cli"; fi

swift build -c "$CONFIG" --product SpendBar
swift build -c "$CONFIG" --product spendbar-cli
swift build -c "$CONFIG" --product SpendBarWidget

BIN=".build/$CONFIG"
APP="build/SpendBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/SpendBar" "$APP/Contents/MacOS/SpendBar"
cp Sources/SpendBar/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $APP_ID" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# WidgetKit extension, embedded as an .appex (sandboxed; entitlements in Packaging/).
APPEX="$APP/Contents/PlugIns/SpendBarWidget.appex"
mkdir -p "$APPEX/Contents/MacOS" "$APPEX/Contents/Resources"
cp "$BIN/SpendBarWidget" "$APPEX/Contents/MacOS/SpendBarWidget"
cp Packaging/SpendBarWidget-Info.plist "$APPEX/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $WIDGET_ID" "$APPEX/Contents/Info.plist"
printf 'XPC!????' > "$APPEX/Contents/PkgInfo"

if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$IDENTITY\""; then
  echo "note: signing identity '$IDENTITY' not found; signing ad-hoc. Fine for the app; for the widget see scripts/make-signing-identity.sh." >&2
  IDENTITY="-"
fi

sign() { # target identifier [entitlements]
  local args=(--force --sign "$IDENTITY" --identifier "$2" --timestamp=none)
  [ -n "${3:-}" ] && args+=(--entitlements "$3")
  codesign "${args[@]}" "$1"
}

sign "$APPEX" "$WIDGET_ID" Packaging/SpendBarWidget.entitlements
sign "$APP" "$APP_ID"
sign "$BIN/spendbar-cli" "$CLI_ID"
echo "signed with '$IDENTITY'$([ "$IDENTITY" = "-" ] && echo ' (ad-hoc)')"
codesign --verify --deep --strict "$APP" && echo "signature verified"

# Optional: install (copy + re-sign in place, since copying can disturb the seal) and re-register the widget.
if [ -n "${INSTALL_TO:-}" ]; then
  rm -rf "$INSTALL_TO/SpendBar.app"
  cp -R "$APP" "$INSTALL_TO/SpendBar.app"
  sign "$INSTALL_TO/SpendBar.app/Contents/PlugIns/SpendBarWidget.appex" "$WIDGET_ID" Packaging/SpendBarWidget.entitlements
  sign "$INSTALL_TO/SpendBar.app" "$APP_ID"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALL_TO/SpendBar.app" >/dev/null 2>&1 || true
  pluginkit -a "$INSTALL_TO/SpendBar.app/Contents/PlugIns/SpendBarWidget.appex" 2>/dev/null || true
  echo "installed to $INSTALL_TO/SpendBar.app"
fi
echo "app: $APP   cli: $BIN/spendbar-cli"
