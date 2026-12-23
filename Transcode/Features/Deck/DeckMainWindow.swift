import AppKit
import SwiftUI
import TranscodeCore
import UniformTypeIdentifiers

/// The main window: one fixed-size deck. A screen on top, the key row along the bottom.
struct MainWindow: View {
    @Environment(AppModel.self) private var model

    private var deck: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                DeckScreen()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                DeckTopKeys()
            }
            KeyRow()
                .frame(height: Deck.Size.keyRowHeight)
        }
        .frame(width: Deck.Size.window.width, height: Deck.Size.window.height)
        .background(Deck.body)
        .foregroundStyle(Deck.ink)
        .deckControls()
        .overlay { DeckOverlayHost().deckControls() } // sheets and alerts get the deck's mono type and keys too
    }

    var body: some View {
        @Bindable var model = model
        // The hidden title bar keeps a 32 pt safe area at the top. A spacer the size of the deck minus that
        // area sizes the window; the deck itself is drawn over the whole window, title bar area included.
        Color.clear
            .frame(width: Deck.Size.window.width, height: Deck.Size.window.height - Deck.Size.titleBarInset)
            .overlay(alignment: .top) {
                deck.offset(y: -Deck.Size.titleBarInset)
            }
            .background(Deck.body)
            .background(WindowConfigurator(fixed: true))
        .onDrop(of: [.fileURL], isTargeted: $model.isDropTargeted) { providers in
            loadURLs(providers) { model.open($0) }
            return true
        }
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            #if DEBUG
            if SnapshotTour.isEnabled || DesignRender.isEnabled { return }
            #endif
            if !args.contains("-skipOnboarding") { TranscodeOnboarding.showIfNeeded(model) }
        }
    }
}

/// Collects file URLs from drop providers on the main actor.
func loadURLs(_ providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
    Task { @MainActor in
        var urls: [URL] = []
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let item = try? await p.loadItem(forTypeIdentifier: UTType.fileURL.identifier),
               let url = (item as? URL) ?? (item as? Data).flatMap({ URL(dataRepresentation: $0, relativeTo: nil) }) {
                urls.append(url)
            }
        }
        if !urls.isEmpty { completion(urls) }
    }
}

/// What fills the deck above the keys.
struct DeckScreen: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.sidebarSelection {
        case .queue: QueueScreen()
        case .completed, .library: LogScreen()
        case .presets: PresetLibraryScreen()
        }
    }
}

// MARK: - Window

/// Hides the system's coloured window buttons (the deck draws its own keys) and, for the deck, fixes the size.
struct WindowConfigurator: NSViewRepresentable {
    var fixed = false

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { configure(view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { configure(nsView.window) }
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = true
        }
        if fixed { window.styleMask.remove(.resizable) }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(Deck.body)
        window.collectionBehavior.insert(.fullScreenNone)
    }
}

extension View {
    /// For secondary windows: deck background and controls, the deck's own window keys.
    func deckWindow(fixed: Bool = false) -> some View {
        self.padding(.top, 8)
            .overlay(alignment: .topLeading) { WindowKeys().padding(.leading, 18).padding(.top, 14) }
            .background(Deck.body)
            .foregroundStyle(Deck.ink)
            .deckControls()
            .background(WindowConfigurator(fixed: fixed))
            .ignoresSafeArea()
    }
}

/// The deck's own window keys: close and minimise, as two small square keys.
struct WindowKeys: View {
    var body: some View {
        HStack(spacing: 8) {
            key("×", label: "Close window") { NSApp.keyWindow?.performClose(nil) }
            key("−", label: "Minimise window") { NSApp.keyWindow?.miniaturize(nil) }
        }
    }

    private func key(_ glyph: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(glyph)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(width: 18, height: 18)
                .foregroundStyle(Deck.inkSecondary)
                .background(Deck.chip, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                .overlay(alignment: .bottom) { Rectangle().fill(Color.black.opacity(0.15)).frame(height: 1) }
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .deckHelp(label)
    }
}

/// The top-left corner of the deck: the window keys, and Back beside them on PRESETS and HISTORY, where macOS
/// keeps Back: the same spot on every screen.
struct DeckTopKeys: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 14) {
            WindowKeys()
            if model.sidebarSelection != .queue { BackKey() }
        }
        .padding(.leading, 22)
        .padding(.top, 18)
    }
}

/// Back to the queue from PRESETS and HISTORY. Esc works too, unless a sheet or alert is open (Esc closes that).
struct BackKey: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Button { model.sidebarSelection = .queue } label: {
            HStack(spacing: 6) {
                PixelIcon("arrow-left", size: 12)
                Text("QUEUE").font(.system(size: 11, weight: .semibold, design: .monospaced)).tracking(0.6)
                Text("esc").font(.system(size: 10, design: .monospaced)).foregroundStyle(Deck.inkSecondary)
            }
        }
        .buttonStyle(DeckButtonStyle(kind: .panel, height: 22))
        .keyboardShortcut(.cancelAction)
        .disabled(overlayOpen)
        .accessibilityLabel("Back to the queue")
        .accessibilityIdentifier("back-to-queue")
        .deckHelp("Back to the queue (Esc)")
    }

    private var overlayOpen: Bool {
        model.showFormatSheet || model.showSaveTo || model.unsupportedItem != nil || model.compareItem != nil
            || model.showPreview || model.showCapabilities || model.deckAlert != nil || model.queue.errorAlert != nil
    }
}

// MARK: - Key row

/// ADD · FORMAT · EDIT · HISTORY · convert · pause · stop. The whole navigation.
struct KeyRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let q = model.queue
        HStack(spacing: 0) {
            key(isOn: false) { model.openPanel() } label: { DeckKeyLabel("ADD", hint: "FILES ⌘O") }
                .disabled(q.hasWork)
                .accessibilityLabel("Add files")
                .accessibilityIdentifier("add-files")
            divider
            key(isOn: model.showFormatSheet || model.sidebarSelection == .presets) {
                // Lit on PRESETS: pressing it again goes back, like HISTORY.
                if model.sidebarSelection == .presets {
                    model.sidebarSelection = .queue
                } else {
                    model.sidebarSelection = .queue
                    model.showFormatSheet.toggle()
                }
            } label: {
                DeckKeyLabel("FORMAT", hint: "FOR ALL ⌘P")
            }
            .disabled(q.hasWork)
            .accessibilityLabel("Format for all files")
            .accessibilityIdentifier("key-format")
            divider
            key(isOn: model.settings.inspectorVisible && model.sidebarSelection == .queue) {
                model.sidebarSelection = .queue
                model.settings.inspectorVisible.toggle()
            } label: { DeckKeyLabel("EDIT", hint: "THIS FILE ⌘I") }
                .disabled(model.focusedItem == nil || q.hasWork)
                .accessibilityLabel("Edit the selected file")
                .accessibilityIdentifier("toggle-inspector")
            divider
            key(isOn: model.sidebarSelection == .completed) {
                model.sidebarSelection = model.sidebarSelection == .completed ? .queue : .completed
            } label: { DeckKeyLabel("HISTORY", hint: "FINISHED ⌘L") }
                .keyboardShortcut("l", modifiers: [.command])
                .accessibilityLabel("Finished files")
                .accessibilityIdentifier("key-log")
            divider
            key(isOn: q.hasWork) { Task { await q.convertAll() } } label: {
                DeckKeyLabel(hint: q.hasWork ? "CONVERTING" : "CONVERT ⇧⌘↩") { ConvertMark(size: 30) }
            }
            .disabled(!q.hasWork && !canConvert)
            .keyboardShortcut(.return, modifiers: [.command, .shift])
            .accessibilityLabel("Convert all")
            .accessibilityIdentifier("convert-all")
            divider
            key(isOn: q.hasWork && !q.isRunning) {
                Task { q.isRunning ? await q.pauseAll() : await q.resumeAll() }
            } label: {
                DeckKeyLabel(hint: q.hasWork && !q.isRunning ? "RESUME" : "PAUSE") {
                    HStack(spacing: 6) {
                        Rectangle().frame(width: 8, height: 28)
                        Rectangle().frame(width: 8, height: 28)
                    }
                }
            }
            .disabled(!q.hasWork)
            .accessibilityLabel(q.isRunning ? "Pause all" : "Resume all")
            divider
            key(isOn: false) {
                model.deckAlert = DeckAlert(
                    title: "STOP ALL?",
                    message: String(localized: "Files being converted go back to the queue. Nothing half-made is kept."),
                    confirm: "STOP", cancel: "KEEP GOING", destructive: true
                ) { Task { await q.cancelAll() } }
            } label: {
                DeckKeyLabel(hint: "STOP") { Rectangle().frame(width: 26, height: 26) }
            }
            .disabled(!q.hasWork)
            .accessibilityLabel("Stop all")
        }
        .background(Deck.keyRow)
        .overlay(alignment: .top) { Rectangle().fill(Deck.line).frame(height: 1) }
    }

    private var canConvert: Bool {
        !model.queue.readyItems.isEmpty || model.queue.items.contains { $0.status == .failed || $0.status == .cancelled }
    }

    private var divider: some View { Rectangle().fill(Deck.line).frame(width: 1) }

    private func key<L: View>(isOn: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> L) -> some View {
        Button(action: action, label: label)
            .buttonStyle(DeckKeyStyle(isOn: isOn))
    }
}

// MARK: - Alerts and sheets

/// A deck alert: a title, one sentence, two keys. Replaces `.alert`, `.confirmationDialog` and NSAlert.
struct DeckAlert: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var confirm: String = "OK"
    var cancel: String? = nil
    var destructive = false
    var onConfirm: () -> Void = {}
    var onCancel: () -> Void = {}
}

/// Everything that floats over the deck: alerts, sheets, the drop highlight.
struct DeckOverlayHost: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ZStack {
            if model.isDropTargeted {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Deck.red, style: StrokeStyle(lineWidth: 3, dash: [10, 8]))
                    .background(Deck.body.opacity(0.6), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay { Text("DROP TO ADD").font(Deck.display(36)) }
                    .padding(16)
                    .allowsHitTesting(false)
            }
            if model.showSaveTo {
                Color.black.opacity(0.12)
                    .contentShape(Rectangle())
                    .onTapGesture { model.showSaveTo = false }
                    .accessibilityHidden(true)
                SaveToMenu()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 30)
                    .padding(.bottom, 286) // just above the SAVE TO card
                    .onExitCommand { model.showSaveTo = false }
            }
            if model.showFormatSheet {
                DeckSheet(onClose: { model.showFormatSheet = false }) { FormatSheet() }
            }
            if let item = model.unsupportedItem {
                DeckSheet(onClose: { model.unsupportedItem = nil }) { UnsupportedSheet(item: item) }
            }
            if let item = model.compareItem {
                DeckSheet(onClose: { model.compareItem = nil }) { CompareView(item: item) }
            }
            if model.showPreview, let item = model.focusedItem {
                DeckSheet(onClose: { model.showPreview = false }) {
                    PreviewPanel(item: item, large: true).frame(width: 900, height: 540)
                }
            }
            if model.showCapabilities {
                DeckSheet(onClose: { model.showCapabilities = false }) { CapabilitiesView(inSheet: true) }
            }
            if let alert = model.deckAlert ?? model.queue.errorAlert.map({ DeckAlert(title: "SOMETHING WENT WRONG", message: $0) }) {
                DeckAlertView(alert: alert) {
                    if model.deckAlert != nil { model.deckAlert = nil } else { model.queue.errorAlert = nil }
                }
            }
        }
    }
}

/// A sheet over the deck: dims the deck, Esc or the × key closes it.
struct DeckSheet<Content: View>: View {
    var onClose: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        ZStack {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .onTapGesture(perform: onClose)
            VStack(alignment: .trailing, spacing: 0) {
                Button(action: onClose) {
                    Text("×").font(.system(size: 14, weight: .semibold, design: .monospaced)).frame(width: 24, height: 24)
                }
                .buttonStyle(DeckButtonStyle(kind: .panel, height: 24))
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close")
                .padding([.top, .trailing], 12)
                content
                    .padding([.horizontal, .bottom], 20)
            }
            .background(Deck.body, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Deck.line, lineWidth: 1))
            .frame(maxWidth: 1080, maxHeight: 660)
        }
        .transition(.opacity)
    }
}

/// The alert card: two keys along the bottom. Return confirms, Esc cancels.
struct DeckAlertView: View {
    let alert: DeckAlert
    let dismiss: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.18).ignoresSafeArea()
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(alert.title).font(Deck.display(28)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    Text(alert.message).font(.system(size: 15, design: .monospaced)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(24)
                HStack(spacing: 0) {
                    if let cancel = alert.cancel {
                        Button {
                            alert.onCancel()
                            dismiss()
                        } label: { DeckKeyLabel(cancel, hint: "ESC") }
                            .buttonStyle(DeckKeyStyle())
                            .keyboardShortcut(.cancelAction)
                        Rectangle().fill(Deck.line).frame(width: 1)
                    }
                    Button {
                        alert.onConfirm()
                        dismiss()
                    } label: {
                        VStack(spacing: 4) {
                            Text(alert.confirm).font(Deck.display(30))
                            Text("RETURN").font(.system(size: 10, design: .monospaced)).tracking(0.8).opacity(0.75)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(alert.destructive ? Deck.onRed : Deck.onInverse)
                        .background(alert.destructive ? Deck.red : Deck.inverse)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.defaultAction)
                }
                .frame(height: 72)
                .overlay(alignment: .top) { Rectangle().fill(Deck.line).frame(height: 1) }
            }
            .frame(width: 440)
            .background(Deck.float, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Deck.line, lineWidth: 1))
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }
}
