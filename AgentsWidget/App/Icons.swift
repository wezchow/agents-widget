// Icons.swift — Lucide icon set (ISC license, bundled as SVG resources)
// Line-style icons matching the panel's Linear × Raycast visual language.
// macOS NSImage renders SVG natively (macOS 11+); `isTemplate` turns the
// black strokes into an alpha mask that SwiftUI tints via foregroundStyle,
// so one asset serves active / inactive / hover states.

import AppKit
import SwiftUI

enum LucideIcon {
    /// Cache of loaded template images (4 assets, loaded once)
    private static var cache: [String: NSImage] = [:]

    static func image(_ name: String) -> NSImage? {
        if let cached = cache[name] { return cached }
        // `.process("Resources)` places the SVGs at the resource bundle root
        guard let url = Bundle.module.url(forResource: name, withExtension: "svg") else { return nil }
        guard let img = NSImage(contentsOfFile: url.path) else { return nil }
        img.isTemplate = true
        cache[name] = img
        return img
    }
}

/// One Lucide icon at a given point size, tinted by the current foreground
/// style. `interpolated` rendering keeps the 24×24 strokes crisp when scaled.
struct IconView: View {
    let name: String
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let img = LucideIcon.image(name) {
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
