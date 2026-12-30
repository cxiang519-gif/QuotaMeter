#!/bin/bash
# QuotaMeter build script.
#   ./build.sh            Build ./QuotaMeter.app next to this script (ad-hoc signed).
#   ./build.sh --install  Build, then copy to /Applications and launch.
#
# Desktop widget note: macOS ignores WidgetKit extensions in ad-hoc signed
# apps, so the widget in the public build stays dormant. To enable it,
# create signing.local.sh next to this script (never commit it) with:
#   QM_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)"
#   QM_TEAM="TEAMID"
# and rebuild; the App Group id is derived from your team.
set -euo pipefail
cd "$(dirname "$0")"

SDK="$(xcrun --show-sdk-path)"
echo "Using SDK: $SDK"
APP="$PWD/QuotaMeter.app"
SRC="$PWD/Sources"

QM_SIGN_IDENTITY="-"
QM_TEAM=""
if [ -f "$PWD/signing.local.sh" ]; then
  . "$PWD/signing.local.sh"
fi
GEN="$(mktemp -d)"
if [ -n "$QM_TEAM" ]; then
  GROUP="$QM_TEAM.group.local.quotameter.app"
  printf 'let qmWidgetGroupID: String? = "%s"\n' "$GROUP" > "$GEN/GroupID.swift"
  echo "Signing: development certificate, team $QM_TEAM"
else
  GROUP=""
  printf 'let qmWidgetGroupID: String? = nil\n' > "$GEN/GroupID.swift"
  echo "Signing: ad-hoc (widget embedded; system will ignore it)"
fi

# Widget extension first, into staging: a compile failure aborts
# before anything else is touched.
APPEX_STAGE="$GEN/QuotaMeterWidget.appex"
mkdir -p "$APPEX_STAGE/Contents/MacOS"
cp "$SRC/widget/WidgetInfo.plist" "$APPEX_STAGE/Contents/Info.plist"
/usr/bin/swiftc -swift-version 5 -O -target arm64-apple-macos14.0 -sdk "$SDK" \
  -application-extension -Xlinker -e -Xlinker _NSExtensionMain \
  -file-prefix-map "$PWD=." \
  "$SRC/widget/QuotaMeterWidget.swift" "$SRC/widget/WidgetSnapshot.swift" "$GEN/GroupID.swift" \
  -o "$APPEX_STAGE/Contents/MacOS/QuotaMeterWidget" \
  -framework WidgetKit -framework SwiftUI -framework AppIntents
echo "Widget compiled"

STAGE="$GEN/QuotaMeter.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" "$STAGE/Contents/PlugIns"
cp "$SRC/Info.plist" "$STAGE/Contents/Info.plist"
/usr/bin/swiftc -swift-version 5 -O -sdk "$SDK" \
  -import-objc-header "$SRC/bridge.h" \
  -file-prefix-map "$PWD=." \
  "$SRC/main.swift" "$SRC/stats.swift" "$SRC/shortcuts.swift" "$SRC/l10n.swift" \
  "$SRC/cookieimport.swift" "$SRC/widget/WidgetSnapshot.swift" "$GEN/GroupID.swift" \
  -framework WidgetKit \
  -o "$STAGE/Contents/MacOS/QuotaMeter"
ditto "$APPEX_STAGE" "$STAGE/Contents/PlugIns/QuotaMeterWidget.appex"

ICONSET="$GEN/AppIcon.iconset"
mkdir -p "$ICONSET"
/usr/bin/swiftc -swift-version 5 -O -sdk "$SDK" -file-prefix-map "$PWD=." \
  "$SRC/icon.swift" -o "$GEN/qm_icon_gen"
"$GEN/qm_icon_gen" "$ICONSET"
/usr/bin/iconutil -c icns "$ICONSET" -o "$STAGE/Contents/Resources/AppIcon.icns"

/usr/bin/strip "$STAGE/Contents/MacOS/QuotaMeter"
/usr/bin/strip "$STAGE/Contents/PlugIns/QuotaMeterWidget.appex/Contents/MacOS/QuotaMeterWidget"

# Entitlements: the appex is sandboxed; the group entitlement goes
# to both sides when a team is configured. Sign appex first, then
# the app (no --deep).
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  echo '<plist version="1.0"><dict>'
  echo '<key>com.apple.security.app-sandbox</key><true/>'
  if [ -n "$GROUP" ]; then
    echo '<key>com.apple.security.application-groups</key><array>'
    echo "<string>$GROUP</string>"
    echo '</array>'
  fi
  echo '</dict></plist>'
} > "$GEN/appex.entitlements"
{
  echo '<?xml version="1.0" encoding="UTF-8"?>'
  echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  echo '<plist version="1.0"><dict>'
  if [ -n "$GROUP" ]; then
    echo '<key>com.apple.security.application-groups</key><array>'
    echo "<string>$GROUP</string>"
    echo '</array>'
  fi
  echo '</dict></plist>'
} > "$GEN/host.entitlements"
/usr/bin/codesign --force --sign "$QM_SIGN_IDENTITY" \
  --entitlements "$GEN/appex.entitlements" \
  "$STAGE/Contents/PlugIns/QuotaMeterWidget.appex"
if [ -n "$QM_TEAM" ]; then
  /usr/bin/codesign --force --sign "$QM_SIGN_IDENTITY" \
    --entitlements "$GEN/host.entitlements" "$STAGE"
else
  /usr/bin/codesign --force --sign - "$STAGE"
fi

if [ -e "$APP" ]; then
  mv "$APP" "$APP.previous-$(date +%Y%m%d-%H%M%S)"
  echo "Previous build kept as QuotaMeter.app.previous-*"
fi
ditto "$STAGE" "$APP"
echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x QuotaMeter 2>/dev/null || true
  sleep 1
  if [ -e /Applications/QuotaMeter.app ]; then
    mv /Applications/QuotaMeter.app \
       "/Applications/QuotaMeter.app.previous-$(date +%Y%m%d-%H%M%S)"
  fi
  cp -R "$APP" /Applications/QuotaMeter.app
  open /Applications/QuotaMeter.app
  echo "Installed and launched /Applications/QuotaMeter.app"
fi
