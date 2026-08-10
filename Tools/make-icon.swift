// Generates AppIcon.icns. Run: swift Tools/make-icon.swift
//
// Midnight-blue squircle, warm lamp glow low and centred, desk lamp glyph in
// amber — the same lamp.desk symbol the menu bar uses, so the app reads as one
// thing in the menu bar and in Finder.

import AppKit

let outDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

// macOS icon geometry: art sits inset from the canvas, corners are a superellipse.
let inset: CGFloat = 0.0977       // fraction of canvas per side
let cornerFraction: CGFloat = 0.2237  // of the squircle's own width

let deepTop    = NSColor(srgbRed: 0.043, green: 0.059, blue: 0.149, alpha: 1)
let deepBottom = NSColor(srgbRed: 0.094, green: 0.125, blue: 0.278, alpha: 1)
let amber      = NSColor(srgbRed: 1.000, green: 0.792, blue: 0.376, alpha: 1)
let glow       = NSColor(srgbRed: 1.000, green: 0.741, blue: 0.302, alpha: 1)

/// Superellipse ("squircle") path — a plain rounded rect reads visibly wrong
/// next to real macOS icons.
func squircle(in rect: CGRect) -> NSBezierPath {
    let r = rect.width * cornerFraction
    let path = NSBezierPath()
    let (x, y, w, h) = (rect.minX, rect.minY, rect.width, rect.height)
    let c = r * 0.55   // control-point pull, approximates continuous curvature

    path.move(to: CGPoint(x: x + r, y: y))
    path.line(to: CGPoint(x: x + w - r, y: y))
    path.curve(to: CGPoint(x: x + w, y: y + r),
               controlPoint1: CGPoint(x: x + w - c, y: y),
               controlPoint2: CGPoint(x: x + w, y: y + c))
    path.line(to: CGPoint(x: x + w, y: y + h - r))
    path.curve(to: CGPoint(x: x + w - r, y: y + h),
               controlPoint1: CGPoint(x: x + w, y: y + h - c),
               controlPoint2: CGPoint(x: x + w - c, y: y + h))
    path.line(to: CGPoint(x: x + r, y: y + h))
    path.curve(to: CGPoint(x: x, y: y + h - r),
               controlPoint1: CGPoint(x: x + c, y: y + h),
               controlPoint2: CGPoint(x: x, y: y + h - c))
    path.line(to: CGPoint(x: x, y: y + r))
    path.curve(to: CGPoint(x: x + r, y: y),
               controlPoint1: CGPoint(x: x, y: y + c),
               controlPoint2: CGPoint(x: x + c, y: y))
    path.close()
    return path
}

func render(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }

    let art = CGRect(x: s * inset, y: s * inset,
                     width: s * (1 - 2 * inset), height: s * (1 - 2 * inset))
    let shape = squircle(in: art)

    // Body
    ctx.saveGState()
    shape.addClip()
    NSGradient(starting: deepBottom, ending: deepTop)?
        .draw(in: art, angle: 90)

    // A pool of light low in the frame, as a true radial with an explicit
    // radius. NSGradient's path/rect variants fill the whole bounding box, which
    // either leaves a hard rectangular edge or washes the navy out to brown.
    // Clipping to the squircle and bounding the radius keeps the glow local.
    let center = CGPoint(x: art.midX + art.width * 0.02,
                         y: art.minY + art.height * 0.26)
    if let cg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                           colors: [glow.withAlphaComponent(0.52).cgColor,
                                    glow.withAlphaComponent(0.16).cgColor,
                                    glow.withAlphaComponent(0.0).cgColor] as CFArray,
                           locations: [0.0, 0.45, 1.0]) {
        ctx.drawRadialGradient(cg,
                               startCenter: center, startRadius: 0,
                               endCenter: center, endRadius: art.width * 0.46,
                               options: [])
    }
    ctx.restoreGState()

    // Glyph
    let pt = s * 0.44
    let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .regular)
        .applying(NSImage.SymbolConfiguration(paletteColors: [amber]))
    if let symbol = NSImage(systemSymbolName: "lamp.desk.fill",
                            accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg) {
        let sz = symbol.size
        let origin = CGPoint(x: (s - sz.width) / 2,
                             y: (s - sz.height) / 2 - s * 0.01)
        symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    // Hairline rim so the icon holds an edge on dark desktops.
    NSColor.white.withAlphaComponent(0.10).setStroke()
    shape.lineWidth = max(1, s * 0.004)
    shape.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

// iconutil expects exactly these names.
let variants: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for (name, px) in variants {
    guard let data = render(size: px) else {
        FileHandle.standardError.write("failed rendering \(name)\n".data(using: .utf8)!)
        exit(1)
    }
    try data.write(to: outDir.appendingPathComponent("\(name).png"))
}
print("wrote \(variants.count) sizes to \(outDir.path)")
