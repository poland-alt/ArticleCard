#!/bin/bash
# Builds build/ArticleCard.app from the Swift package. Works with full Xcode or with only
# the Command Line Tools.
#
#   scripts/build-app.sh             build the app
#   scripts/build-app.sh --dmg       also make build/ArticleCard-<version>.dmg and its SHA-256
#
# Environment (all optional):
#   CONFIG             release (default) or debug
#   VERSION            version string; defaults to the VERSION file
#   BUILD_NUMBER       build number; defaults to the number of git commits, or 1
#   SU_FEED_URL        Sparkle update feed (https). With SU_PUBLIC_ED_KEY, switches updates on.
#   SU_PUBLIC_ED_KEY   Sparkle public EdDSA key
#   CODESIGN_IDENTITY  "Developer ID Application: …" to sign properly; default is ad-hoc ("-")
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-$(cat VERSION)}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
IDENTITY="${CODESIGN_IDENTITY:--}"
BUNDLE_ID="app.articlecard.ArticleCard"
APP="build/ArticleCard.app"
CONFIG="${CONFIG:-release}"
NAME="Article Card"
if [ "${ARTICLECARD_PREVIEW:-0}" = 1 ]; then
  APP="build/Article Card Preview.app"
  BUNDLE_ID="app.articlecard.ArticleCard.preview"
  NAME="Article Card Preview"
  unset SU_FEED_URL SU_PUBLIC_ED_KEY
fi

echo "Building ArticleCard $VERSION ($BUILD_NUMBER)…"
# A universal build needs full Xcode; with only the Command Line Tools this Mac's own architecture is built.
swift build -c "$CONFIG" --arch arm64 --arch x86_64 --product ArticleCardApp 2>/dev/null \
  || swift build -c "$CONFIG" --product ArticleCardApp
BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --arch x86_64 --show-bin-path 2>/dev/null || true)"
[ -x "$BIN_DIR/ArticleCardApp" ] || BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp -X "$BIN_DIR/ArticleCardApp" "$APP/Contents/MacOS/ArticleCard"
# The card template: edit these to change the look of the card.
cp -X ArticleCard/Resources/{clipping,binding,toner,fold-copy}.png "$APP/Contents/Resources/"
cp -X ArticleCard/Resources/card.html ArticleCard/Resources/card.css ArticleCard/Resources/lookalike-fonts.json "$APP/Contents/Resources/"
[ -f scripts/AppIcon.icns ] && cp -X scripts/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Sparkle, when the package includes it.
SPARKLE="$(find .build -type d -name Sparkle.framework -path '*macos*' 2>/dev/null | head -1)"
UPDATES=0
if [ -n "$SPARKLE" ]; then
  cp -RX "$SPARKLE" "$APP/Contents/Frameworks/"
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/ArticleCard" 2>/dev/null || true
  if [ -n "${SU_FEED_URL:-}" ] && [ -n "${SU_PUBLIC_ED_KEY:-}" ]; then UPDATES=1; fi
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleExecutable</key><string>ArticleCard</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>$NAME</string>
	<key>CFBundleDisplayName</key><string>$NAME</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.video</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>NSHumanReadableCopyright</key><string></string>
$( [ "$UPDATES" = 1 ] && cat <<SPARKLEKEYS
	<key>SUFeedURL</key><string>$SU_FEED_URL</string>
	<key>SUPublicEDKey</key><string>$SU_PUBLIC_ED_KEY</string>
	<key>SUEnableAutomaticChecks</key><true/>
	<key>SUEnableInstallerLauncherService</key><true/>
SPARKLEKEYS
)
</dict>
</plist>
PLIST

# Entitlements: the sandbox with two permissions. A sandboxed app that updates itself with
# Sparkle also has to be allowed to talk to Sparkle's own helper services.
ENT="$(mktemp -t articlecard-entitlements).plist"
cp scripts/ArticleCard.entitlements "$ENT"
if [ "$UPDATES" = 1 ]; then
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.mach-lookup.global-name array" "$ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.mach-lookup.global-name:0 string $BUNDLE_ID-spks" "$ENT"
  /usr/libexec/PlistBuddy -c "Add :com.apple.security.temporary-exception.mach-lookup.global-name:1 string $BUNDLE_ID-spki" "$ENT"
fi

# Sign inside-out. With a Developer ID the hardened runtime is on. An ad-hoc ("unsigned")
# build cannot use it: the hardened runtime refuses to load a bundled framework unless both
# carry the same Team ID, and ad-hoc signatures have none. The sandbox applies either way.
SIGN=(codesign --force --timestamp=none --sign "$IDENTITY")
[ "$IDENTITY" != "-" ] && SIGN=(codesign --force --options runtime --timestamp --sign "$IDENTITY")
if [ -d "$APP/Contents/Frameworks/Sparkle.framework" ]; then
  FW="$APP/Contents/Frameworks/Sparkle.framework"
  for item in "$FW/Versions/B/XPCServices/Installer.xpc" "$FW/Versions/B/XPCServices/Downloader.xpc" \
              "$FW/Versions/B/Autoupdate" "$FW/Versions/B/Updater.app"; do
    [ -e "$item" ] && "${SIGN[@]}" "$item"
  done
  "${SIGN[@]}" "$FW"
fi
"${SIGN[@]}" --entitlements "$ENT" "$APP"
rm -f "$ENT"
codesign --verify --deep --strict "$APP"
echo "Built $APP"

if [ "${1:-}" = "--dmg" ]; then
  DMG="build/ArticleCard-$VERSION.dmg"
  STAGE="$(mktemp -d)"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  rm -f "$DMG"
  hdiutil create -volname "Article Card" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
  shasum -a 256 "$DMG" | tee "$DMG.sha256"
fi
