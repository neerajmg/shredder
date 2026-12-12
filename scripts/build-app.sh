#!/bin/bash
# Builds a universal (Apple silicon + Intel) Shredder.app with the command-line
# tool inside, signs both ad hoc (no Apple Developer account needed), and
# writes a zip plus SHA-256 checksums to dist/.
#
#   VERSION=0.1.0 BUNDLE_ID=local.shredder.Shredder scripts/build-app.sh
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${VERSION:-0.1.0}
BUNDLE_ID=${BUNDLE_ID:-local.shredder.Shredder}
DIST=dist
APP="$DIST/Shredder.app"

rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"

ARCHS=(arm64 x86_64)
for arch in "${ARCHS[@]}"; do
  echo "Building for $arch..."
  swift build -c release --arch "$arch" >/dev/null
done

universal() { # product -> destination
  lipo -create -output "$2" ".build/arm64-apple-macosx/release/$1" ".build/x86_64-apple-macosx/release/$1"
}
universal ShredderApp "$APP/Contents/MacOS/Shredder"
universal shredder "$APP/Contents/Helpers/shredder"
universal shredder "$DIST/shredder"

echo "Drawing the icon..."
ICONSET=$(mktemp -d)/AppIcon.iconset
swift scripts/make-icon.swift "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Shredder</string>
  <key>CFBundleDisplayName</key><string>Shredder</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleExecutable</key><string>Shredder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSHumanReadableCopyright</key><string>Open source. No warranty: this tool destroys data on purpose.</string>
</dict>
</plist>
PLIST

echo "Signing (ad hoc)..."
codesign --force --sign - --timestamp=none "$APP/Contents/Helpers/shredder"
codesign --force --sign - --timestamp=none "$APP"
codesign --force --sign - --timestamp=none "$DIST/shredder"
codesign --verify --strict "$APP"

echo "Packaging..."
ditto -c -k --keepParent "$APP" "$DIST/Shredder-$VERSION.zip"
(cd "$DIST" && shasum -a 256 "Shredder-$VERSION.zip" shredder > SHA256SUMS)

echo
echo "Built:"
ls -lh "$DIST" | tail -n +2
lipo -info "$APP/Contents/MacOS/Shredder"
cat "$DIST/SHA256SUMS"
