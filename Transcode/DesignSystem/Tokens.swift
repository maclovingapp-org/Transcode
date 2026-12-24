import SwiftUI

/// Spacing, radii and motion used everywhere. Colours come from `Studio`.
/// Type uses four system sizes: 11 pt (.subheadline), 13 pt (.body, .headline), 15 pt (.title3), 22 pt (.title).
enum Tokens {
    enum Spacing {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    enum Radius {
        static let card: CGFloat = 8
        static let thumbnail: CGFloat = 8
        static let control: CGFloat = 8
        static let dropZone: CGFloat = 16
    }

    enum Size {
        static let cardMinWidth: CGFloat = 250
        static let cardMaxWidth: CGFloat = 340
        static let ring: CGFloat = 44
    }
}

enum Motion {
    static let layout = Animation.spring(duration: 0.35, bounce: 0.15)
    static let hover = Animation.easeOut(duration: 0.12)
    static let fade = Animation.easeInOut(duration: 0.2)

    /// Springs when motion is allowed, a gentle fade when Reduce Motion is on.
    static func layout(_ reduceMotion: Bool) -> Animation { reduceMotion ? fade : layout }
}

extension View {
    /// `withAnimation`-style modifier that respects Reduce Motion.
    func motion<V: Equatable>(_ value: V, reduceMotion: Bool) -> some View {
        animation(Motion.layout(reduceMotion), value: value)
    }

    /// Technical readouts: tabular digits.
    func technical() -> some View {
        font(.subheadline.monospacedDigit())
    }
}

extension Color {
    /// A card or tile on a pane. Plain fills, so scrolling and hovering stay cheap.
    static let cardFill = Studio.pane
    static let cardStroke = Studio.hairline
    static let cardStrokeHover = Color.white.opacity(0.22)
}
