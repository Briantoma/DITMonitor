#!/bin/zsh
# Builds DIT Monitor.app with the Command Line Tools (no Xcode needed). Runs the tests first.
#   ./build.sh           build into build/
#   ./build.sh install   build, copy to /Applications and open it
#   ./build.sh icon      redraw Resources/AppIcon.icns from tools/make_icon.swift
#   ./build.sh dmg       build, then build/DITMonitor.dmg (app + Applications shortcut) for a GitHub release
set -euo pipefail
cd "${0:A:h}"

if [ "${1:-}" = "icon" ]; then
  mkdir -p build
  swiftc tools/make_icon.swift -o build/make_icon
  ./build/make_icon build/icon_1024.png
  /bin/rm -rf build/AppIcon.iconset
  mkdir build/AppIcon.iconset
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon_1024.png --out "build/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) build/icon_1024.png --out "build/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
  echo "Wrote Resources/AppIcon.icns"
  exit
fi

mkdir -p build
swiftc -O Sources/Core.swift Sources/Log.swift Sources/Push.swift Sources/PhoneEvents.swift tests/main.swift -o build/tests
./build/tests

APP="build/DIT Monitor.app"
/bin/rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Universal: one binary for Apple Silicon and Intel Macs.
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -target $arch-apple-macos13.0 Sources/*.swift -o build/BackupMonitor-$arch
done
lipo -create build/BackupMonitor-arm64 build/BackupMonitor-x86_64 -output "$APP/Contents/MacOS/BackupMonitor"
cp Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns Resources/OzColor-*.png LICENSE "$APP/Contents/Resources/"
cp relay/README.md "$APP/Contents/Resources/RelaySetup.md"
# Signing identity: SIGN_ID if set, else a Developer ID Application certificate (needed for other
# Macs, with notarization), else an Apple Development one, else ad hoc.
SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | grep -m1 -o '"Developer ID Application: [^"]*"' | tr -d '"' || true)}"
SIGN_ID="${SIGN_ID:-$(security find-identity -v -p codesigning | grep -m1 -o '"Apple Development: [^"]*"' | tr -d '"' || true)}"
case "$SIGN_ID" in
  "Developer ID Application:"*) codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP" ;;
  "")                           codesign --force --sign - "$APP" ;;
  *)                            codesign --force --options runtime --sign "$SIGN_ID" "$APP" ;;
esac
echo "Built $APP, signed: ${SIGN_ID:-ad hoc}"

if [ "${1:-}" = "install" ]; then
  /usr/bin/osascript -e 'tell application id "fr.oz-color.backupmonitor" to quit' 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x BackupMonitor >/dev/null || break; sleep 0.5; done
  /bin/rm -rf "/Applications/DIT Monitor.app" "/Applications/Backup Monitor.app"
  /usr/bin/ditto "$APP" "/Applications/DIT Monitor.app"
  open "/Applications/DIT Monitor.app"
  echo "Installed in /Applications"
fi

if [ "${1:-}" = "dmg" ]; then
  /bin/rm -rf build/dmg build/DITMonitor.dmg
  mkdir build/dmg
  /usr/bin/ditto "$APP" "build/dmg/DIT Monitor.app"
  ln -s /Applications build/dmg/Applications
  hdiutil create -quiet -volname "DIT Monitor" -srcfolder build/dmg -fs HFS+ -format UDZO build/DITMonitor.dmg
  /bin/rm -rf build/dmg
  # Notarized when signed with Developer ID and the notarytool login is saved under NOTARY_PROFILE
  # (once: xcrun notarytool store-credentials oz-color-notary --apple-id ... --team-id ...).
  NOTARY_PROFILE="${NOTARY_PROFILE:-oz-color-notary}"
  case "$SIGN_ID" in
    "Developer ID Application:"*)
      if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        codesign --force --timestamp --sign "$SIGN_ID" build/DITMonitor.dmg
        xcrun notarytool submit build/DITMonitor.dmg --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple build/DITMonitor.dmg
        spctl -a -t open --context context:primary-signature -v build/DITMonitor.dmg
      else
        echo "Not notarized: no notarytool login saved as \"$NOTARY_PROFILE\"."
      fi ;;
    *) echo "Not notarized: needs a Developer ID Application certificate." ;;
  esac
  echo "Built build/DITMonitor.dmg (v$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist))"
fi
