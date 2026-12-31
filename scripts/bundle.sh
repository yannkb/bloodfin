#!/bin/sh
# Builds "dist/Bloodfin.app". With --install, also puts it in /Applications (the old copy goes to the Trash).
# With --dmg, also makes a disk image of it to hand out.
set -eu
cd "$(dirname "$0")/.."
PATH="$HOME/.blood/bin:$PATH"

name="Bloodfin"
version=$(sed -n 's/^pub const VERSION: str = "\(.*\)"$/\1/p' src/state/api.blood)
app="dist/$name.app"
python3 scripts/mpv.py
rm -rf dist
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" dist/icon.iconset
blood build --release -o "$app/Contents/MacOS/bloodfin"

# mpv and what it needs come with the app, each with its licence.
ditto mpv/lib "$app/Contents/Frameworks"
ditto mpv/licences "$app/Contents/Resources/Licences"
ditto licences "$app/Contents/Resources/Licences"
cp LICENSE "$app/Contents/Resources/Licences/bloodfin LICENSE"
rm "$app/Contents/Frameworks/libmpv.dylib"
built=$(otool -L "$app/Contents/MacOS/bloodfin" | sed -n 's|^[[:space:]]*\(/.*/libmpv\.[0-9]*\.dylib\) (.*|\1|p')
install_name_tool -change "$built" "@executable_path/../Frameworks/$(basename "$built")" "$app/Contents/MacOS/bloodfin"
for library in "$app/Contents/Frameworks/"*.dylib; do
    install_name_tool -id "@rpath/$(basename "$library")" "$library"
    codesign --force --sign - "$library"
done
if otool -L "$app/Contents/MacOS/bloodfin" "$app/Contents/Frameworks/"*.dylib | grep -E '^[[:space:]]+/' | grep -vE '^[[:space:]]+/(usr/lib|System)/'; then
    echo "bundle: the app needs something that isn't in it" >&2; exit 1
fi

# The icon: one SVG, rendered by the system at each size.
swift - assets/icon.svg dist/icon.iconset <<'SWIFT'
import AppKit
let src = NSImage(contentsOfFile: CommandLine.arguments[1])!
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = size * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        src.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
        let name = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2] + "/" + name))
    }
}
SWIFT
iconutil -c icns dist/icon.iconset -o "$app/Contents/Resources/icon.icns"
rm -r dist/icon.iconset

# Many home servers speak plain http, which macOS refuses to bundled apps unless they ask for it.
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>$name</string>
  <key>CFBundleExecutable</key><string>bloodfin</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundleIdentifier</key><string>local.bloodfin</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.entertainment</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>To reach a Jellyfin server in your home.</string>
</dict>
</plist>
PLIST
plutil -lint -s "$app/Contents/Info.plist"
# What we hand out has a certificate of our own (scripts/identity.sh). The Keychain ties an entry to the very build that made it,
# unless Apple issued the certificate: only then the next build gets in without asking. So a copy for this Mac takes one of
# those if there is one. Never one to hand out: it has its owner's email address in it.
sign=-
if security find-identity -p codesigning | grep -q '"Bloodfin"'; then sign=Bloodfin; fi
if [ "${1:-}" = "--install" ]; then
    apple=$(security find-identity -v -p codesigning | sed -n 's/.*) \([0-9A-F]\{40\}\) "Apple Development: .*/\1/p' | head -1)
    if [ -n "$apple" ]; then sign=$apple; fi
fi
codesign --force --sign "$sign" "$app"
codesign --verify --strict "$app"
echo "built $app"

if [ "${1:-}" = "--install" ]; then
    dest="/Applications/$name.app"
    # Copied beside it first, so that a full disk leaves the old one where it is.
    rm -rf "$dest.new"
    ditto "$app" "$dest.new" || { rm -rf "$dest.new"; exit 1; }
    if [ -e "$dest" ]; then mv "$dest" "$HOME/.Trash/$name $(date +%Y%m%d-%H%M%S).app"; fi
    mv "$dest.new" "$dest"
    echo "installed $dest"
fi
if [ "${1:-}" = "--dmg" ]; then
    image="dist/$name-$version-arm64.dmg"
    mkdir dist/image
    ditto "$app" "dist/image/$name.app"
    ln -s /Applications dist/image/Applications
    hdiutil create -quiet -volname "$name $version" -srcfolder dist/image -format UDZO "$image"
    rm -r dist/image
    hdiutil verify -quiet "$image"
    echo "built $image"
fi
