// Icons.swift — Lucide icon set (ISC license, bundled as SVG resources)
// Line-style icons matching the panel's Linear × Raycast visual language.
// macOS NSImage renders SVG natively (macOS 11+).
//
// Tinting: NSStatusItem-hosted SwiftUI does not reliably tint template
// NSImages via foregroundStyle (the menu-bar bot rendered invisible —
// measured zero blue pixels on a working-state screenshot). So icons are
// tinted at the NSImage level with `.sourceAtop` compositing, cached per
// (name, color). This works identically inside popovers and the menu bar.

import AppKit
import SwiftUI

enum LucideIcon {
    private static var templateCache: [String: NSImage] = [:]
    private static var tintedCache: [String: NSImage] = [:]

    /// Untemplated, untinted source image
    private static func template(_ name: String) -> NSImage? {
        if let cached = templateCache[name] { return cached }
        guard let url = Bundle.module.url(forResource: name, withExtension: "svg") else { return nil }
        guard let img = NSImage(contentsOfFile: url.path) else { return nil }
        templateCache[name] = img
        return img
    }

    /// The icon with strokes composited to the given color (cached).
    /// Falls back to the raw template image if compositing fails.
    static func tinted(_ name: String, color: NSColor) -> NSImage? {
        let key = name + "|" + color.hexString
        if let cached = tintedCache[key] { return cached }
        guard let base = template(name) else { return nil }
        let side = Int(max(base.size.width, base.size.height)) * 4   // 4x raster for crisp scaling
        guard side > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                          isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0) else { return base }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        base.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        color.set()
        NSRect(x: 0, y: 0, width: side, height: side).fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: base.size)
        out.addRepresentation(rep)
        tintedCache[key] = out
        return out
    }
}

extension NSColor {
    var hexString: String {
        let r = Int(round(redComponent * 255)), g = Int(round(greenComponent * 255)), b = Int(round(blueComponent * 255))
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}

/// One Lucide icon at a given point size, in an explicit tint color.
/// Color is baked into the raster (see LucideIcon.tinted) — works in the
/// menu bar, popovers and windows alike.
struct IconView: View {
    let name: String
    var size: CGFloat = 16
    var tint: Color = .primary

    init(_ name: String, size: CGFloat = 16, tint: Color = .primary) {
        self.name = name
        self.size = size
        self.tint = tint
    }

    var body: some View {
        Group {
            if let img = LucideIcon.tinted(name, color: NSColor(tint)) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
            } else {
                // Unreachable in a correct bundle; keeps previews alive
                RoundedRectangle(cornerRadius: 2).stroke(lineWidth: 1.5)
            }
        }
        .frame(width: size, height: size)
    }
}
