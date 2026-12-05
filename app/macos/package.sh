#!/bin/sh
# Build oi.app for macOS and a distributable zip.
#   sh macos/package.sh
#   VERSION=0.2.0 sh macos/package.sh
set -eu
cd "$(dirname "$0")/.."

VERSION="${VERSION:-0.1.0}"
ARCH="$(uname -m)"
case "$ARCH" in
    arm64) ARCH_NAME="arm64" ;;
    x86_64) ARCH_NAME="x86_64" ;;
    *) echo "unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

zig build -Doptimize=small -Dversion="$VERSION"

DIST="$PWD/dist"
APP="$DIST/oi.app"
rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp zig-out/bin/oi-app "$APP/Contents/MacOS/oi-app"
cp assets/icon.icns "$APP/Contents/Resources/oi.icns"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>oi</string>
    <key>CFBundleDisplayName</key><string>oi</string>
    <key>CFBundleIdentifier</key><string>dev.oi.app</string>
    <key>CFBundleExecutable</key><string>oi-app</string>
    <key>CFBundleIconFile</key><string>oi.icns</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
EOF

plutil -lint "$APP/Contents/Info.plist" >/dev/null
xattr -cr "$APP" 2>/dev/null || true
codesign --force --deep --sign - "$APP" >/dev/null

ZIP="$DIST/oi-app-macos-$ARCH_NAME.zip"
COPYFILE_DISABLE=1 ditto -c -k --norsrc --noextattr --noacl --noqtn --keepParent "$APP" "$ZIP"
(cd "$DIST" && shasum -a 256 "oi.app/Contents/MacOS/oi-app" "$(basename "$ZIP")" > checksums.txt)

echo "oi.app: $APP"
echo "zip:    $ZIP"
echo "sums:   $DIST/checksums.txt"
