import AppKit
import CoreText
import SwiftUI

/// The Field Recorder "deck" look: one grey device, a pixel display face, one red.
/// Light only (owner decision, 2026-11-14); nothing here is a system control colour.
enum Deck {
    // MARK: Colours

    /// The deck body (the window itself).
    static let body = rgb(0xE3E3E1)
    /// Raised panels and boxes on the deck.
    static let panel = rgb(0xC9C9C7)
    /// The key row along the bottom.
    static let keyRow = rgb(0xCBCBC9)
    /// A pressed or chosen key.
    static let keyDown = rgb(0xB4B4B2)
    /// Unselected chips and segments.
    static let chip = rgb(0xB3B3B1)
    /// Popovers, menus and alerts float in this.
    static let float = rgb(0xEDEDEB)
    /// Text fields.
    static let field = rgb(0xF7F7F5)
    /// Lines between keys and rows.
    static let line = rgb(0xB5B5B3)
    static let hairline = rgb(0xBDBDBB)
    /// Text.
    static let ink = rgb(0x2B2B2B)
    static let inkSecondary = rgb(0x5E5E5C)
    static let inkTertiary = rgb(0x8E8E8C)
    /// Inverted (selected) surfaces and the text on them.
    static let inverse = rgb(0x2B2B2B)
    static let onInverse = rgb(0xFFFFFF)
    /// The one accent. Convert, record, errors.
    static let red = Color(nsColor: NSColor(srgbRed: 0xD0 / 255, green: 0x20 / 255, blue: 0x1B / 255, alpha: 1))
    static let onRed = Color.white
    static let warning = rgb(0xB5530F)
    static let amber = Color(nsColor: NSColor(srgbRed: 0xF2 / 255, green: 0xB3 / 255, blue: 0x3D / 255, alpha: 1))
    static let good = rgb(0x2F7A3B)

    // MARK: Type

    /// The pixel display face (Handjet at weight 600) for readouts, titles and key labels.
    static func display(_ size: CGFloat) -> Font { Font(displayNSFont(size)) }
    /// Labels in caps: small, tracked.
    static let caption = Font.system(size: 11, weight: .semibold, design: .monospaced)
    static let mono = Font.system(size: 13, design: .monospaced)
    static let monoSmall = Font.system(size: 12, design: .monospaced)

    /// Handjet's PostScript name; the bundled file is a variable font.
    static let displayFontName = "Handjet-Regular"
    static let displayWeight: CGFloat = 600

    /// Handjet at the deck's weight, set through the variable font's `wght` axis.
    static func displayNSFont(_ size: CGFloat) -> NSFont {
        let wght = 0x7767_6874 // 'wght'
        let descriptor = CTFontDescriptorCreateWithAttributes([
            kCTFontNameAttribute: displayFontName,
            kCTFontVariationAttribute: [wght: displayWeight]
        ] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil) as NSFont
    }

    // MARK: Metrics

    enum Size {
        /// The deck is a fixed-size device.
        static let window = CGSize(width: 1200, height: 720)
        static let keyRowHeight: CGFloat = 104
        /// The hidden title bar's safe area at the top of the window.
        static let titleBarInset: CGFloat = 32
        static let leftColumn: CGFloat = 520
        /// Where every screen's title starts, below the window keys.
        static let screenTop: CGFloat = 56
        /// The right panel's side margins: more room on the outer edge.
        static let panelLeading: CGFloat = 36
        static let panelTrailing: CGFloat = 52
        static let radius: CGFloat = 10
        static let smallRadius: CGFloat = 6
    }

    /// Registers the bundled Handjet font for this process. Call once at launch.
    static func registerFonts() {
        guard let url = Bundle.main.url(forResource: "Handjet-Variable", withExtension: "ttf") else {
            assertionFailure("Handjet-Variable.ttf missing from the bundle")
            return
        }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }

    /// Transcode is light only: the deck has one set of colours.
    private static func rgb(_ hex: UInt32) -> Color {
        Color(nsColor: NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                               green: CGFloat((hex >> 8) & 0xFF) / 255,
                               blue: CGFloat(hex & 0xFF) / 255,
                               alpha: 1))
    }
}

extension View {
    /// Small tracked caps label ("PRESET FOR ALL FILES").
    func deckCaption() -> some View {
        font(Deck.caption).tracking(1.1).foregroundStyle(Deck.inkSecondary).textCase(.uppercase)
    }

    /// A raised panel on the deck.
    func deckPanel(padding: CGFloat = 14) -> some View {
        self.padding(padding)
            .background(Deck.panel, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
    }
}

/// The dotted meter used for every progress readout.
struct DeckMeter: View {
    var value: Double
    var height: CGFloat = 6
    var tint: Color = Deck.ink

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Dots(color: Deck.inkTertiary.opacity(0.7))
                Dots(color: tint)
                    .frame(width: geo.size.width * max(0, min(1, value)))
                    .clipped()
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(Text(value, format: .percent.precision(.fractionLength(0))))
    }

    private struct Dots: View {
        let color: Color
        var body: some View {
            Canvas { ctx, size in
                var x: CGFloat = 0
                while x < size.width {
                    ctx.fill(Path(CGRect(x: x, y: 0, width: 2, height: size.height)), with: .color(color))
                    x += 5
                }
            }
        }
    }
}

/// The convert mark: the brand honeycomb, filled red.
struct ConvertMark: View {
    var size: CGFloat = 30
    var color: Color = Deck.red

    var body: some View {
        Hexagon()
            .fill(color)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    /// A pointy-top hexagon with softened corners, matching the app icon's shape.
    struct Hexagon: nonisolated Shape {
        nonisolated func path(in rect: CGRect) -> Path {
            let w = rect.width, h = rect.height
            let pts = [
                CGPoint(x: w * 0.5, y: 0),
                CGPoint(x: w * 0.95, y: h * 0.25),
                CGPoint(x: w * 0.95, y: h * 0.75),
                CGPoint(x: w * 0.5, y: h),
                CGPoint(x: w * 0.05, y: h * 0.75),
                CGPoint(x: w * 0.05, y: h * 0.25)
            ].map { CGPoint(x: $0.x + rect.minX, y: $0.y + rect.minY) }
            let r = min(w, h) * 0.07
            var path = Path()
            for i in pts.indices {
                let p = pts[i], prev = pts[(i + pts.count - 1) % pts.count], next = pts[(i + 1) % pts.count]
                let a = point(from: p, toward: prev, distance: r)
                let b = point(from: p, toward: next, distance: r)
                if i == 0 { path.move(to: a) } else { path.addLine(to: a) }
                path.addQuadCurve(to: b, control: p)
            }
            path.closeSubpath()
            return path
        }

        nonisolated private func point(from p: CGPoint, toward q: CGPoint, distance d: CGFloat) -> CGPoint {
            let dx = q.x - p.x, dy = q.y - p.y
            let len = max(0.001, (dx * dx + dy * dy).squareRoot())
            return CGPoint(x: p.x + dx / len * d, y: p.y + dy / len * d)
        }
    }
}
