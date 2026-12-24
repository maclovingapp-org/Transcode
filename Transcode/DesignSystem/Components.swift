import SwiftUI

/// Small capsule used for codec / resolution / duration on thumbnails.
struct Badge: View {
    let text: String
    var symbol: String? = nil
    var prominent = false

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(text)
        }
        .font(.subheadline.weight(.semibold))
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background {
            if prominent {
                Capsule().fill(Studio.blue)
            } else {
                Capsule().fill(.black.opacity(0.65))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The app's progress bar. Drawn by hand so it keeps its colour when the window is in the background.
struct ProgressLine: View {
    var value: Double
    var tint: Color = Studio.greenText
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fraction = max(0, min(1, value))
        Capsule()
            .fill(Color.white.opacity(0.13))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule()
                        .fill(tint)
                        .frame(width: fraction == 0 ? 0 : max(geo.size.height, geo.size.width * fraction))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: fraction)
                }
            }
            .frame(height: 5)
            .accessibilityElement()
            .accessibilityLabel("Progress")
            .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
    }
}

/// Section title inside the inspector and settings.
struct SectionLabel: View {
    let title: LocalizedStringKey
    let symbol: String

    var body: some View {
        Label(title, systemImage: symbol)
            .symbolRenderingMode(.hierarchical)
    }
}

/// Key/value row for technical details.
struct DetailRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        LabeledContent(label) {
            Text(value).technical().foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

/// Status line with an icon + text (colour is never the only signal).
struct StatusLabel: View {
    let text: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        Label {
            Text(text).lineLimit(2)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
        .font(.body)
    }
}

extension Color {
    static let success = Color.green
    static let caution = Color.orange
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
