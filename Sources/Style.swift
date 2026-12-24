import AppKit
import SwiftUI

// MARK: - Fonts

/// Orbitron for headings, Rajdhani for text (`brew install --cask font-orbitron font-rajdhani`); DIN if missing.
enum JarvisFont {
    private static func font(_ family: String, _ size: CGFloat, _ weight: Font.Weight) -> Font {
        let name = NSFontManager.shared.availableFontFamilies.contains(family) ? family : "DIN Alternate"
        return Font.custom(name, size: size).weight(weight)
    }
    static func head(_ size: CGFloat) -> Font { font("Orbitron", size, .bold) }
    static func body(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font { font("Rajdhani", size, weight) }
}

// MARK: - Shapes

/// A box with two corners cut, the HUD way.
struct Bracket: Shape {
    var cut: CGFloat = 10
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX + cut, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY - cut))
        p.addLine(to: CGPoint(x: r.maxX - cut, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        p.addLine(to: CGPoint(x: r.minX, y: r.minY + cut))
        p.closeSubpath()
        return p
    }
}
