import AppKit
import SwiftUI

/// The main window's shared measurements.
enum Metrics {
    static let barControlHeight: CGFloat = 34
    /// The near-black line between flush panes.
    static let paneGap: CGFloat = 2
    static let sidebarWidth: CGFloat = 228
    /// Sidebar content starts below the window's traffic lights.
    static let trafficLightsInset: CGFloat = 46
    static let sidebarRowHeight: CGFloat = 28
    /// The side panel on the right of a screen.
    static let panelWidth: CGFloat = 320
    /// Segmented tabs: track height and the inset around the chosen tab.
    static let tabTrackHeight: CGFloat = 28
    static let tabInset: CGFloat = 2
}

/// The bar across the top of a screen: a charcoal strip with the display and grey control capsules.
struct TopBar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 10) { content }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Studio.pane)
            .overlay(alignment: .bottom) { Studio.gap.frame(height: Metrics.paneGap) }
    }
}

/// The screen's title and a short status, on a black display at the leading end of the bar.
struct BarTitle: View {
    var title: LocalizedStringKey
    var subtitle: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.headline)
                .foregroundStyle(Studio.lcdDigits)
                .accessibilityAddTraits(.isHeader)
            if !subtitle.isEmpty {
                Text(subtitle)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Studio.lcdCaption)
                    .contentTransition(.numericText())
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Studio.lcd, in: shape)
        .overlay(shape.strokeBorder(Studio.hairline))
        .layoutPriority(1)
    }
}

/// A grey capsule that holds one or more bar controls.
struct BarGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 3)
            .frame(height: Metrics.barControlHeight)
            .background(Studio.capsule, in: Capsule())
    }
}

/// A button or menu inside a `BarGroup`: plain on the capsule, a lighter disc on hover.
struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    /// A view of its own, so hover and disabled states also work where a style is called by hand (onboarding).
    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.body.weight(.medium))
                .padding(.horizontal, 8)
                .frame(minWidth: 32, minHeight: Metrics.barControlHeight - 6)
                .foregroundStyle(.white.opacity(isEnabled ? 0.94 : 0.35))
                .background(configuration.isPressed ? Studio.capsuleOn
                            : (isHovered && isEnabled ? Studio.miniButton : .clear), in: Capsule())
                .contentShape(Capsule())
                .onHover { isHovered = $0 }
        }
    }
}

/// A screen's one main action: a filled capsule, lit green to start converting.
struct MainActionStyle: ButtonStyle {
    var fill: Color = Studio.blue
    /// Stretches across its column instead of hugging its words.
    var fills = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, fill: fill, fills: fills)
    }

    /// A view of its own, so hover and disabled states also work where a style is called by hand (onboarding).
    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let fill: Color
        let fills: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(.headline)
                .lineLimit(1)
                .foregroundStyle(.white.opacity(isEnabled ? 1 : 0.4))
                .padding(.horizontal, 12)
                .frame(height: Metrics.barControlHeight)
                .background(isEnabled ? fill : Studio.capsule, in: Capsule())
                .overlay(Capsule().fill(.white.opacity(configuration.isPressed ? 0.16 : (isHovered && isEnabled ? 0.08 : 0))))
                .contentShape(Capsule())
                .fixedSize(horizontal: !fills, vertical: true)
                .onHover { isHovered = $0 }
        }
    }
}

/// An icon-only bar button with a tooltip and an accessible name.
struct BarIconButton: View {
    var title: LocalizedStringKey
    var symbol: String
    var help: LocalizedStringKey
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 18)
                .accessibilityLabel(title)
        }
        .buttonStyle(BarButtonStyle())
        .help(help)
    }
}

/// The small chevron that marks a bar control as a menu.
struct BarChevron: View {
    var body: some View {
        Image(systemName: "chevron.down")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

/// A search field in the bar. ⌘F (Edit › Find) focuses it through `focus`.
struct BarSearchField: View {
    @Binding var text: String
    var prompt: LocalizedStringKey
    var focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused(focus)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: Metrics.barControlHeight)
        .frame(minWidth: 150, idealWidth: 220, maxWidth: 260)
        // Two fills instead of a stroke: a stroked capsule leaves specks at its ends.
        .background(Studio.well, in: Capsule().inset(by: 1))
        .background(focus.wrappedValue ? Studio.tint : Studio.button, in: Capsule())
    }
}

// MARK: - Side panel

/// The inspector on the right of a screen: a charcoal column, flush with the panes around it.
struct SidePanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(width: Metrics.panelWidth)
            .frame(maxHeight: .infinity)
            .background(Studio.inspector)
            .clipped()
            .padding(.leading, Metrics.paneGap)
            .background(Studio.gap)
    }
}

/// Segmented tabs: a grey track with the chosen tab filled in blue, equal inset all round.
struct CapsuleTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let tabs: [(value: Value, title: LocalizedStringKey, symbol: String)]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.offset) { _, tab in
                let on = tab.value == selection
                Button {
                    selection = tab.value
                } label: {
                    Label(tab.title, systemImage: tab.symbol)
                        .font(.body.weight(on ? .semibold : .regular))
                        .labelStyle(.titleAndIcon)
                        .frame(maxWidth: .infinity)
                        .frame(height: Metrics.tabTrackHeight - 2 * Metrics.tabInset)
                        .background {
                            if on { RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Studio.blue) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white.opacity(on ? 1 : 0.72))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(Metrics.tabInset)
        .frame(height: Metrics.tabTrackHeight)
        .background(Studio.button, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// A two-way switch whose segments are real buttons with their own names.
struct CapsuleSwitch: View {
    let left: (title: LocalizedStringKey, accessibility: LocalizedStringKey)
    let right: (title: LocalizedStringKey, accessibility: LocalizedStringKey)
    let isRight: Bool
    let onLeft: () -> Void
    let onRight: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            segment(left.title, on: !isRight, action: onLeft).accessibilityLabel(left.accessibility)
            segment(right.title, on: isRight, action: onRight).accessibilityLabel(right.accessibility)
        }
        .padding(Metrics.tabInset)
        .frame(height: Metrics.tabTrackHeight)
        .background(Studio.button, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .fixedSize()
    }

    private func segment(_ title: LocalizedStringKey, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(on ? .semibold : .regular))
                .padding(.horizontal, 14)
                .frame(height: Metrics.tabTrackHeight - 2 * Metrics.tabInset)
                .background {
                    if on { RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Studio.blue) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(on ? 1 : 0.72))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - Sidebar rows

/// One compact navigation row (13 pt label, 14 pt symbol in an 18 pt column, 28 pt tall, 8 pt corners).
/// Shared by the main window's sidebar and Settings.
struct SidebarRow: View {
    let title: LocalizedStringKey
    let symbol: String
    var count: Int = 0
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(isSelected ? 1 : 0.65))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if count > 0 {
                    Text(count, format: .number)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(isSelected ? 0.85 : 0.6))
                        .contentTransition(.numericText())
                }
            }
            .padding(.horizontal, 10)
            .frame(height: Metrics.sidebarRowHeight)
            .background {
                shape.fill(isSelected ? Studio.blue : (isHovered ? Studio.hover : .clear))
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A sidebar section heading.
struct SidebarHeading: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Alerts

/// A question or notice, shown with the system alert. Replaces ad-hoc NSAlerts in views.
struct AppAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var confirm: String = String(localized: "OK")
    var cancel: String? = nil
    var destructive = false
    var onConfirm: () -> Void = {}
    var onCancel: () -> Void = {}
}

extension View {
    /// Presents `alert` with the standard alert. Clearing the binding dismisses it.
    func appAlert(_ alert: Binding<AppAlert?>) -> some View {
        let current = alert.wrappedValue
        return self.alert(current?.title ?? "", isPresented: Binding(
            get: { alert.wrappedValue != nil },
            set: { if !$0 { alert.wrappedValue = nil } }
        ), presenting: current) { a in
            Button(a.confirm, role: a.destructive ? .destructive : nil) { a.onConfirm() }
            if let cancel = a.cancel {
                Button(cancel, role: .cancel) { a.onCancel() }
            }
        } message: { a in
            Text(a.message)
        }
    }
}

// MARK: - Auxiliary windows

/// Small windows that live outside the scene graph (Settings, acknowledgements): standard title bar
/// area with real traffic lights, full-size content.
enum AuxWindow {
    private static var windows: [String: NSWindow] = [:]

    static func window(id: String) -> NSWindow? { windows[id] }

    static func close(id: String) {
        windows[id]?.close()
    }

    static func show<C: View>(id: String, title: String, size: CGSize, minSize: CGSize? = nil, fullSizeContent: Bool = true,
                              @ViewBuilder content: () -> C) {
        if let existing = windows[id] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if minSize != nil { style.insert(.resizable) }
        if fullSizeContent { style.insert(.fullSizeContentView) }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: style, backing: .buffered, defer: false)
        window.title = title
        if fullSizeContent {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
        }
        if let minSize { window.contentMinSize = minSize }
        window.backgroundColor = NSColor(Studio.pane)
        window.contentView = NSHostingView(rootView: content())
        window.isReleasedWhenClosed = false
        window.center()
        windows[id] = window
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { _ = windows.removeValue(forKey: id) }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
