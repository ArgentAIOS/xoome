#!/bin/bash
# Build XooMe.app from a SwiftPM executable, sign with Developer ID, and
# (optionally) notarize via the ArgentOS keychain profile.
#
# Usage:
#   ./build-app.sh              # build + sign
#   ./build-app.sh --notarize   # build + sign + notarize + staple
#   ./build-app.sh --run        # build + sign + launch

set -euo pipefail

cd "$(dirname "$0")"

CONFIG=release
APP_NAME=XooMe
BUNDLE_ID="${BUNDLE_ID:-com.jasonbrashear.xoome}"
IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Jason Brashear (F2DH8T4BVH)}"
TEAM_ID="${TEAM_ID:-F2DH8T4BVH}"
NOTARY_PROFILE="${APPLE_KEYCHAIN_PROFILE:-ArgentOS}"

NOTARIZE=0
RUN=0
DMG=0
for arg in "$@"; do
  case "$arg" in
    --notarize) NOTARIZE=1 ;;
    --run) RUN=1 ;;
    --dmg) DMG=1 ;;
  esac
done

# 1. Compile
echo "▶ swift build -c $CONFIG"
swift build -c "$CONFIG" --arch arm64

BIN_PATH=".build/arm64-apple-macosx/$CONFIG/$APP_NAME"
[ -f "$BIN_PATH" ] || BIN_PATH=".build/release/$APP_NAME"
[ -f "$BIN_PATH" ] || { echo "✗ Could not find built executable"; exit 1; }

# 2. Assemble .app bundle
APP_DIR="build/$APP_NAME.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp Resources/Info.plist "$APP_DIR/Contents/Info.plist"
[ -f Resources/icon.icns ] && cp Resources/icon.icns "$APP_DIR/Contents/Resources/icon.icns"

# 2.5. Bundle libopus into Frameworks/ and rewrite the install_name so the
#      app doesn't depend on a Homebrew install path at the user's Mac.
LIBOPUS_SRC="$(brew --prefix opus 2>/dev/null)/lib/libopus.0.dylib"
if [ -f "$LIBOPUS_SRC" ]; then
  mkdir -p "$APP_DIR/Contents/Frameworks"
  cp "$LIBOPUS_SRC" "$APP_DIR/Contents/Frameworks/libopus.0.dylib"
  # The Cellar copy may be a symlink; cp followed it. Make writable so we can
  # rewrite the LC_ID_DYLIB and the executable's reference to it.
  chmod 755 "$APP_DIR/Contents/Frameworks/libopus.0.dylib"
  install_name_tool -id "@rpath/libopus.0.dylib" \
    "$APP_DIR/Contents/Frameworks/libopus.0.dylib"
  # Rewrite the executable's reference from /opt/homebrew/... to @rpath
  OLD_REF=$(otool -L "$APP_DIR/Contents/MacOS/$APP_NAME" \
    | awk '/libopus/ {print $1}' | head -1)
  if [ -n "$OLD_REF" ]; then
    install_name_tool -change "$OLD_REF" "@rpath/libopus.0.dylib" \
      "$APP_DIR/Contents/MacOS/$APP_NAME"
  fi
  install_name_tool -add_rpath "@executable_path/../Frameworks" \
    "$APP_DIR/Contents/MacOS/$APP_NAME" 2>/dev/null || true
fi

# 3. Sign
echo "▶ codesign with Developer ID + hardened runtime"
# Sign nested dylibs first.
if [ -d "$APP_DIR/Contents/Frameworks" ]; then
  for lib in "$APP_DIR/Contents/Frameworks/"*.dylib; do
    [ -f "$lib" ] && codesign --force --options runtime \
      --sign "$IDENTITY" --timestamp "$lib"
  done
fi
codesign --force --deep --options runtime \
  --entitlements Resources/entitlements.plist \
  --sign "$IDENTITY" \
  --timestamp \
  "$APP_DIR"

codesign --verify --deep --strict --verbose=2 "$APP_DIR" 2>&1 | tail -3

# 4. Notarize
if [ "$NOTARIZE" -eq 1 ]; then
  echo "▶ notarize via keychain profile $NOTARY_PROFILE"
  ZIP="build/$APP_NAME.zip"
  /usr/bin/ditto -c -k --keepParent "$APP_DIR" "$ZIP"
  xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_DIR"
  rm -f "$ZIP"
  spctl --assess --type execute --verbose=2 "$APP_DIR" 2>&1 | tail -3
fi

# 5. DMG (optional)
if [ "$DMG" -eq 1 ]; then
  DMG_PATH="build/$APP_NAME.dmg"
  rm -f "$DMG_PATH"
  echo "▶ building DMG"
  /usr/bin/hdiutil create -volname "$APP_NAME" \
    -srcfolder "$APP_DIR" \
    -ov -format UDZO "$DMG_PATH" >/dev/null

  if [ "$NOTARIZE" -eq 1 ]; then
    echo "▶ notarizing DMG"
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG_PATH"
  fi
  echo "✓ DMG → $DMG_PATH"
fi

# 6. Launch
if [ "$RUN" -eq 1 ]; then
  echo "▶ launching $APP_DIR"
  open "$APP_DIR"
fi

echo "✓ done — $APP_DIR"
