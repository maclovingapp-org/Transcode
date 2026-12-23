import SwiftUI

/// Small label over pictures (codec, "Before", "After"): mono text on a dark chip, red when prominent.
struct Badge: View {
    let text: String
    var symbol: String? = nil
    var prominent = false

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(.white)
            .background(prominent ? Deck.red : Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityElement(children: .combine)
    }
}

/// Section title inside the inspector: tracked caps, no icon.
struct SectionLabel: View {
    let title: LocalizedStringKey
    let symbol: String

    var body: some View {
        Text(title).deckCaption()
    }
}

/// Key/value row for technical details.
struct DetailRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(Deck.inkSecondary).frame(width: 90, alignment: .leading)
            Text(value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, design: .monospaced))
    }
}

extension Color {
    static let success = Deck.good
    static let caution = Deck.warning
}

/// Formats seconds as h:mm:ss / m:ss.
func formatDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0:00" }
    let s = Int(seconds.rounded())
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

func formatETA(_ seconds: Double?) -> String? {
    guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
    if seconds < 60 { return "\(Int(seconds.rounded())) s left" }
    let f = DateComponentsFormatter()
    f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
    f.unitsStyle = .abbreviated
    return (f.string(from: seconds) ?? "") + " left"
}
