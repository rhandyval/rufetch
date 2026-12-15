#!/bin/bash
# Builds dist/RufEtch.app (universal: arm64 + x86_64) and dist/RufEtch.dmg.
# Usage: scripts/build-app.sh            (both architectures)
#        ARCHS=arm64 scripts/build-app.sh (faster local build)
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-0.3.0}"
ARCHS="${ARCHS:-arm64 x86_64}"
APP="dist/RufEtch.app"

# C compilers record source paths (for __FILE__ in mke2fs); keep them relative to the repository.
for arch in $ARCHS; do
    swift build -c release --arch "$arch" -Xcc "-ffile-prefix-map=$PWD/="
done

rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# The icon is drawn by make-icon from the logo in RufEtchBrand.
ICONSET=".build/AppIcon.iconset"
rm -rf "$ICONSET"
swift build -c release --product make-icon
"$(swift build -c release --show-bin-path)/make-icon" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

for bin in RufEtch rufetch-helper mke2fs; do
    inputs=()
    for arch in $ARCHS; do inputs+=(".build/$arch-apple-macosx/release/$bin"); done
    lipo -create "${inputs[@]}" -output "$APP/Contents/MacOS/$bin"
    # Debug-map entries name the build machine's object files; the shipped app needs none of them.
    strip -S "$APP/Contents/MacOS/$bin"
done

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>RufEtch</string>
    <key>CFBundleDisplayName</key><string>RufEtch</string>
    <key>CFBundleIdentifier</key><string>com.valcrine.rufetch</string>
    <key>CFBundleExecutable</key><string>RufEtch</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>Disk Image</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.iso-image</string>
                <string>com.apple.disk-image-udif</string>
                <string>public.zip-archive</string>
                <string>org.gnu.gnu-zip-archive</string>
                <string>org.tukaani.xz-archive</string>
                <string>public.bzip2-archive</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

cp LICENSE "$APP/Contents/Resources/LICENSE"
# mke2fs is GPLv2 code from e2fsprogs, built from ThirdParty/e2fsprogs: ship its notices with it.
mkdir -p "$APP/Contents/Resources/Licenses"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/Licenses/THIRD_PARTY_NOTICES.md"
cp ThirdParty/e2fsprogs/NOTICE "$APP/Contents/Resources/Licenses/e2fsprogs-NOTICE.txt"
cp ThirdParty/e2fsprogs/COPYING.uuid "$APP/Contents/Resources/Licenses/e2fsprogs-libuuid-COPYING.txt"

# Ad-hoc signature with the hardened runtime.
codesign --force --deep --options runtime --sign - "$APP"

STAGING="dist/dmg"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/"
ln -s /Applications "$STAGING/Applications"
hdiutil create -quiet -volname "RufEtch" -srcfolder "$STAGING" -ov -format UDZO "dist/RufEtch.dmg"
rm -rf "$STAGING"

echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/RufEtch")) and dist/RufEtch.dmg"
