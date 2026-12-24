import SwiftUI

/// The studio palette: a dark recording-console look, the same in every system appearance.
/// Views take their colours from here and never write literals.
enum Studio {
    // MARK: Surfaces, from the back to the front

    /// The near-black line between panes.
    static let gap = rgb(0x050507)
    /// Where the files lie.
    static let canvas = rgb(0x141414)
    /// The sidebar, top bars and rows.
    static let pane = rgb(0x262626)
    /// The inspector column.
    static let inspector = rgb(0x282828)
    /// A recessed group inside a pane.
    static let well = rgb(0x1C1C1C)
    /// Selected and hovered rows.
    static let selected = rgb(0x404040)
    static let hover = rgb(0x333333)
    /// Round-button capsules in the control bar, and the lighter disc of a button that's on.
    static let capsule = rgb(0x444444)
    static let capsuleOn = rgb(0x7B7B7B)
    /// Small square buttons and slot buttons.
    static let button = rgb(0x3A3A3A)
    static let miniButton = rgb(0x535353)
    static let hairline = Color.white.opacity(0.09)

    // MARK: The display

    static let lcd = rgb(0x0D0E0D)
    static let lcdDigits = rgb(0xD3E6F5)
    static let lcdCaption = rgb(0x94999D)

    // MARK: Signals

    /// Fill of a switched-on toggle or the chosen tab.
    static let blue = rgb(0x0368B8)
    /// Sliders, switches and default buttons.
    static let tint = rgb(0x1A7CF5)
    /// Blue that stays readable as text and symbols on the dark panes.
    static let accent = rgb(0x58AEFF)
    static let green = rgb(0x138A37)
    static let greenText = rgb(0x4CD471)
    static let gold = rgb(0xA58600)
    static let redText = rgb(0xFF827A)
    static let goldText = rgb(0xE9C53A)

    // MARK: Kinds of file: green video, blue audio, purple pictures

    struct KindColors {
        let fill: Color
        let edge: Color
        let pale: Color
        /// The same hue, readable as a symbol on a dark pane.
        let symbol: Color
    }

    static let videoKind = KindColors(fill: rgb(0x2C983F), edge: rgb(0x3DB653), pale: rgb(0xBFFEC9), symbol: rgb(0x44C55C))
    static let audioKind = KindColors(fill: rgb(0x3870AF), edge: rgb(0x4E8BCF), pale: rgb(0xCAE3FF), symbol: rgb(0x5FA4EE))
    static let imageKind = KindColors(fill: rgb(0x7A3FB0), edge: rgb(0x9A5FD0), pale: rgb(0xEBD6FF), symbol: rgb(0xB57CEB))
    static let unknownKind = KindColors(fill: rgb(0x4A4A4A), edge: rgb(0x6A6A6A), pale: rgb(0xD8D8D8), symbol: rgb(0xE0A030))

    private static func rgb(_ hex: UInt32) -> Color {
        Color(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension View {
    /// The base every window and sheet starts from: always dark, the studio's blue controls, one charcoal surface.
    func studioSurface(_ color: Color = Studio.pane) -> some View {
        tint(Studio.tint)
            .background(color.ignoresSafeArea())
            .environment(\.colorScheme, .dark)
    }
}
