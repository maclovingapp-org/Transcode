import AppKit
import SwiftUI

/// A borderless floating panel that draws deck-styled menus, popovers and tooltips over (and past the edges
/// of) the window. It replaces NSPopover, NSMenu pop-ups and the yellow help tag, which all look native.
@MainActor
final class DeckFloatingPanel {
    enum Placement { case below, above }

    private final class Panel: NSPanel {
        var acceptsKey = true
        override var canBecomeKey: Bool { acceptsKey }
        override var canBecomeMain: Bool { false }
    }

    /// Only one interactive panel is open at a time; opening another closes it.
    private static weak var current: DeckFloatingPanel?

    private let panel: Panel
    private var monitors: [Any] = []
    private weak var parent: NSWindow?
    private let interactive: Bool
    var onClose: (() -> Void)?

    init(content: AnyView, anchor: NSView, placement: Placement, interactive: Bool, offset: CGFloat = 6) {
        self.interactive = interactive
        panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.acceptsKey = interactive
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = !interactive
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        panel.appearance = anchor.window?.effectiveAppearance

        let host = NSHostingView(rootView: content)
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.fittingSize
        host.frame = CGRect(origin: .zero, size: size)
        panel.contentView = host
        parent = anchor.window

        // Position against the anchor, kept on screen.
        let anchorRect = anchor.window?.convertToScreen(anchor.convert(anchor.bounds, to: nil)) ?? .zero
        var origin = CGPoint(x: anchorRect.minX,
                             y: placement == .below ? anchorRect.minY - size.height - offset : anchorRect.maxY + offset)
        if let screen = anchor.window?.screen?.visibleFrame {
            origin.x = min(max(screen.minX + 8, origin.x), screen.maxX - size.width - 8)
            if origin.y < screen.minY + 8 { origin.y = anchorRect.maxY + offset }
            if origin.y + size.height > screen.maxY - 8 { origin.y = anchorRect.minY - size.height - offset }
        }
        panel.setFrame(CGRect(origin: origin, size: size), display: false)
    }

    func show() {
        if interactive {
            Self.current?.close()
            Self.current = self
        }
        parent?.addChildWindow(panel, ordered: .above)
        if interactive {
            panel.makeKeyAndOrderFront(nil)
            installMonitors()
        } else {
            panel.orderFront(nil)
        }
    }

    func close() {
        guard panel.isVisible || !monitors.isEmpty else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if Self.current === self { Self.current = nil }
        parent?.makeKey()
        let done = onClose
        onClose = nil
        done?()
    }

    private func installMonitors() {
        // A click anywhere outside the panel closes it (and is not swallowed).
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.window !== self.panel { self.close() }
            }
            return event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }) { monitors.append(global) }
        // Esc closes.
        if let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            if event.keyCode == 53 {
                MainActor.assumeIsolated { self?.close() }
                return nil
            }
            return event
        }) { monitors.append(keys) }
    }
}

/// Holds the NSView a floating panel anchors to.
private struct PanelAnchor: NSViewRepresentable {
    let onResolve: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onResolve(view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor
private final class AnchorBox {
    weak var view: NSView?
    var panel: DeckFloatingPanel?
}

/// Presents `content` in a deck-styled floating panel while `isPresented` is true.
private struct DeckPopoverModifier<PanelContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let placement: DeckFloatingPanel.Placement
    @ViewBuilder let panelContent: () -> PanelContent
    @Environment(AppModel.self) private var model: AppModel?
    @State private var box = AnchorBox()

    func body(content: Content) -> some View {
        content
            .background(PanelAnchor { box.view = $0 })
            .onChange(of: isPresented, initial: true) { _, show in
                if show { open() } else { box.panel?.close() }
            }
            .onDisappear { box.panel?.close() }
    }

    private func open() {
        guard let anchor = box.view, anchor.window != nil else {
            // The anchor isn't in a window yet (first frame); try again on the next turn.
            DispatchQueue.main.async { if isPresented { open() } }
            return
        }
        box.panel?.close()
        let binding = $isPresented
        let view = AnyView(
            panelContent()
                .environment(model)
                .deckControls()
                .environment(\.dismissDeckPanel, DismissDeckPanel { binding.wrappedValue = false })
        )
        let panel = DeckFloatingPanel(content: view, anchor: anchor, placement: placement, interactive: true)
        panel.onClose = { if binding.wrappedValue { binding.wrappedValue = false } }
        box.panel = panel
        panel.show()
    }
}

/// Closes the deck panel the view sits in.
struct DismissDeckPanel {
    var action: () -> Void = {}
    func callAsFunction() { action() }
}

extension EnvironmentValues {
    @Entry var dismissDeckPanel = DismissDeckPanel()
}

extension View {
    /// A deck-styled popover (replaces `.popover`).
    func deckPopover<C: View>(isPresented: Binding<Bool>, placement: DeckFloatingPanel.Placement = .below,
                              @ViewBuilder content: @escaping () -> C) -> some View {
        modifier(DeckPopoverModifier(isPresented: isPresented, placement: placement, panelContent: content))
    }
}

/// The frame every floating panel shares.
struct DeckFloatChrome<C: View>: View {
    var width: CGFloat?
    @ViewBuilder var content: C

    var body: some View {
        content
            .frame(width: width)
            .padding(10)
            .background(Deck.float, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            // No shadow: a firm edge sets it off the deck.
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Deck.line, lineWidth: 1))
            .padding(2)
            .foregroundStyle(Deck.ink)
    }
}

// MARK: - Tooltips

/// A deck-styled help label shown after a short hover (replaces `.help`).
private struct DeckHelpModifier: ViewModifier {
    let text: Text
    let accessibilityText: String
    @State private var box = AnchorBox()
    @State private var hoverTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .background(PanelAnchor { box.view = $0 })
            .onHover { inside in
                hoverTask?.cancel()
                if inside {
                    hoverTask = Task {
                        try? await Task.sleep(for: .milliseconds(700))
                        guard !Task.isCancelled else { return }
                        show()
                    }
                } else {
                    box.panel?.close()
                    box.panel = nil
                }
            }
            .onDisappear { box.panel?.close() }
            .accessibilityHint(accessibilityText)
    }

    private func show() {
        guard let anchor = box.view, anchor.window != nil else { return }
        let view = AnyView(
            text
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Deck.onInverse)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: 280, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background(Deck.inverse, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(4)
        )
        let panel = DeckFloatingPanel(content: view, anchor: anchor, placement: .above, interactive: false, offset: 2)
        box.panel = panel
        panel.show()
    }
}

extension View {
    func deckHelp(_ key: LocalizedStringKey) -> some View {
        modifier(DeckHelpModifier(text: Text(key), accessibilityText: ""))
    }

    func deckHelp(_ string: String) -> some View {
        modifier(DeckHelpModifier(text: Text(verbatim: string), accessibilityText: string))
    }

    @_disfavoredOverload
    func deckHelp(_ text: Text) -> some View {
        modifier(DeckHelpModifier(text: text, accessibilityText: ""))
    }
}

// MARK: - Secondary windows

/// A small deck-styled window with its own window keys (acknowledgements, welcome).
@MainActor
enum DeckAuxWindow {
    private static var windows: [String: NSWindow] = [:]

    static func close(id: String) {
        windows[id]?.close()
    }

    static func show<C: View>(id: String, title: String, size: CGSize, padded: Bool = true, @ViewBuilder content: () -> C) {
        if let existing = windows[id] {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let deck = content()
            .padding(.horizontal, padded ? 26 : 0)
            .padding(.top, padded ? 50 : 0)
            .padding(.bottom, padded ? 26 : 0)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .overlay(alignment: .topLeading) { WindowKeys().padding(.leading, 18).padding(.top, 16) }
        // Same trick as the main window: a spacer sizes the window below the title bar's safe area, and the deck
        // is drawn over the whole frame.
        let root = Color.clear
            .frame(width: size.width, height: size.height - Deck.Size.titleBarInset)
            .overlay(alignment: .top) { deck.offset(y: -Deck.Size.titleBarInset) }
        .background(Deck.body)
        .foregroundStyle(Deck.ink)
        .deckControls()
        // The content rect excludes the (hidden) title bar; full-size content then fills the whole frame.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: size.width, height: size.height - Deck.Size.titleBarInset),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = title
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = true
        }
        window.contentView = NSHostingView(rootView: root)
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
