#!/bin/sh
# Builds "dist/Bloodfin.app". With --install, also puts it in /Applications (the old copy goes to the Trash).
# With --dmg, also makes a disk image of it to hand out.
set -eu
cd "$(dirname "$0")/.."
PATH="$HOME/.blood/bin:$PATH"

name="Bloodfin"
version=$(sed -n 's/^pub const VERSION: str = "\(.*\)"$/\1/p' src/state/api.blood)
app="dist/$name.app"
rm -rf dist
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" dist/icon.iconset
blood build --release -o "$app/Contents/MacOS/bloodfin"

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
codesign --force --sign - "$app"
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
