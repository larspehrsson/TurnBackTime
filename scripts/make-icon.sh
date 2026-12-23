#!/bin/sh
# Makes Resources/AppIcon.icns from Resources/AppIcon.svg. Only needed after changing the drawing.
set -eu
cd "$(dirname "$0")/.."
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
cat > "$temp/draw.swift" <<'SWIFT'
import AppKit
let svg = NSImage(contentsOfFile: CommandLine.arguments[1])!
for (size, name) in [(16, "16x16"), (32, "16x16@2x"), (32, "32x32"), (64, "32x32@2x"), (128, "128x128"), (256, "128x128@2x"),
                     (256, "256x256"), (512, "256x256@2x"), (512, "512x512"), (1024, "512x512@2x")] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current!.imageInterpolation = .high
    svg.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2] + "/icon_\(name).png"))
}
SWIFT
mkdir "$temp/AppIcon.iconset"
swift "$temp/draw.swift" Resources/AppIcon.svg "$temp/AppIcon.iconset"
iconutil -c icns -o Resources/AppIcon.icns "$temp/AppIcon.iconset"
if [ -n "${1:-}" ]; then cp "$temp"/AppIcon.iconset/*.png "$1"; fi
