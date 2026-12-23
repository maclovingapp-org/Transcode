import AppKit
import MaclovingOnboarding
import SwiftUI
import TranscodeCore

/// Transcode's first-run welcome, drawn as a deck (the owner approved building it by hand instead of the shared
/// template). Three pages; Return continues, Esc skips, and it can be reopened from Help and Settings.
@MainActor
enum TranscodeOnboarding {
    private static let version = 1

    /// Shows the welcome the first time Transcode opens.
    static func showIfNeeded(_ model: AppModel) {
        let record = OnboardingRecord()
        if model.settings.hasCompletedOnboarding { record.markShown(version: version) }
        guard !record.hasShown(version: version) else { return }
        show(model)
    }

    /// Help › Welcome to Transcode, and Settings › Advanced.
    static func show(_ model: AppModel, startPage: Int = 0) {
        DeckAuxWindow.show(id: "welcome", title: MaclovingOnboarding.welcomeTitle, size: CGSize(width: 1000, height: 640), padded: false) {
            WelcomeDeck(onFinish: { finished(model) }, startPage: startPage)
                .environment(model)
        }
    }

    /// Design review: every page as PNGs in `dir` (Transcode is light only).
    static func writeSnapshots(to dir: URL, model: AppModel) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            for page in 0..<3 {
                let view = WelcomeDeck(onFinish: {}, startPage: page)
                    .environment(model)
                    .frame(width: 1000, height: 640)
                    .background(Deck.body)
                    .foregroundStyle(Deck.ink)
                    .deckControls()
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { continue }
                let name = "welcome-\(page + 1).png"
                try? png.write(to: dir.appendingPathComponent(name))
            }
        }
    }

    private static func finished(_ model: AppModel) {
        model.settings.hasCompletedOnboarding = true
        OnboardingRecord().markShown(version: version)
        DeckAuxWindow.close(id: "welcome")
    }
}

private struct WelcomeDeck: View {
    @Environment(AppModel.self) private var model
    let onFinish: () -> Void
    @State private var page: Int
    private let pageCount = 3

    init(onFinish: @escaping () -> Void, startPage: Int = 0) {
        self.onFinish = onFinish
        _page = State(initialValue: startPage)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 30) {
                VStack(alignment: .leading, spacing: 16) {
                    if page == 0 {
                        Image(nsImage: NSApp.applicationIconImage)
                            .resizable()
                            .frame(width: 84, height: 84)
                            .accessibilityHidden(true)
                    }
                    Text("Welcome · \(page + 1) of \(pageCount)").deckCaption()
                    VStack(alignment: .leading, spacing: -8) {
                        ForEach(title.components(separatedBy: "\n"), id: \.self) { line in
                            Text(line).font(Deck.display(46)).lineLimit(1).minimumScaleFactor(0.7)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                    Text(message)
                        .font(.system(size: 16, design: .monospaced))
                        .lineSpacing(3)
                        .frame(maxWidth: 400, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        ForEach(0..<pageCount, id: \.self) { i in
                            Rectangle().fill(i == page ? Deck.ink : Deck.chip).frame(width: 28, height: 6)
                        }
                    }
                    .accessibilityHidden(true)
                }
                .frame(width: 440, alignment: .leading)
                Group {
                    switch page {
                    case 0: StepsPage()
                    case 1: SetupPage()
                    default: WaysInPage()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, 30)
            .padding(.top, 44)
            .frame(maxHeight: .infinity, alignment: .top)

            HStack(spacing: 0) {
                Button(action: onFinish) { DeckKeyLabel("SKIP", hint: "ESC") }
                    .buttonStyle(DeckKeyStyle())
                    .keyboardShortcut(.cancelAction)
                    .disabled(page == pageCount - 1)
                    .frame(width: 250)
                Rectangle().fill(Deck.line).frame(width: 1)
                Button { page -= 1 } label: { DeckKeyLabel("BACK", hint: "←") }
                    .buttonStyle(DeckKeyStyle())
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(page == 0)
                    .frame(width: 250)
                Rectangle().fill(Deck.line).frame(width: 1)
                Button {
                    if page < pageCount - 1 { page += 1 } else { onFinish() }
                } label: {
                    VStack(spacing: 4) {
                        Text(page < pageCount - 1 ? "NEXT" : "START").font(Deck.display(34))
                        Text("RETURN").font(.system(size: 10, design: .monospaced)).tracking(0.8).opacity(0.75)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(Deck.onRed)
                    .background(Deck.red)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(page < pageCount - 1 ? "Next" : "Start Converting")
            }
            .frame(height: 96)
            .background(Deck.keyRow)
            .overlay(alignment: .top) { Rectangle().fill(Deck.line).frame(height: 1) }
        }
    }

    private var title: String {
        switch page {
        case 0: String(localized: "DROP IT IN.\nGET IT SMALLER.")
        case 1: String(localized: "SET IT UP\nONCE.")
        default: String(localized: "CONVERT\nFROM ANYWHERE.")
        }
    }

    private var message: String {
        switch page {
        case 0: String(localized: "Transcode converts video, audio and images on this Mac's own media engine. Nothing is uploaded.")
        case 1: String(localized: "Pick a starting format and where finished files go. You can change both later with FORMAT and SAVE TO on the main screen.")
        default: String(localized: "You don't need the window open. These are optional; Transcode works without them.")
        }
    }
}

private struct StepsPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("The three steps").deckCaption()
            step("1", "FILES", "Drop files or folders on the window, the Dock icon or Finder's Quick Action.")
            step("2", "FORMAT", "Pick one format for everything, or a size limit like 25 MB.")
            step("3", "SAVE TO", "New files land next to the originals unless you choose a folder. Finished ones wait in HISTORY.")
            Text("Reopen this from Help › Welcome to Transcode.").font(Deck.monoSmall).foregroundStyle(Deck.inkSecondary)
        }
    }

    private func step(_ n: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 16) {
            Text(n).font(Deck.display(54)).frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Deck.display(30))
                Text(detail).font(.system(size: 14, design: .monospaced)).foregroundStyle(Deck.inkSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .deckPanel(padding: 16)
        .accessibilityElement(children: .combine)
    }
}

private struct SetupPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 9) {
            Text("Starting format").deckCaption()
            HStack(spacing: 10) {
                ForEach(starters, id: \.0) { id, name, detail in
                    let on = settings.defaultPresetID == id
                    Button {
                        settings.defaultPresetID = id
                        model.queue.globalPresetID = id
                        model.queue.refreshAllSummaries()
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(name.uppercased()).font(Deck.display(22)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Text(detail).font(.system(size: 11, design: .monospaced)).opacity(0.8).lineLimit(3)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, minHeight: 100, maxHeight: .infinity, alignment: .topLeading)
                        .foregroundStyle(on ? Deck.onInverse : Deck.ink)
                        .background(on ? Deck.inverse : Deck.panel, in: RoundedRectangle(cornerRadius: Deck.Size.radius, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Other format").font(.system(size: 13, design: .monospaced))
                Spacer()
                PresetPicker(target: .defaultPreset).labelsHidden()
            }
            Text("Save finished files").deckCaption().padding(.top, 2)
            VStack(alignment: .leading, spacing: 10) {
                DeckPicker("Save finished files", selection: $settings.outputRule) {
                    Text("NEXT TO THE ORIGINAL").tag(OutputRule.sameFolder)
                    Text("ONE FOLDER…").tag(OutputRule.fixedFolder)
                    Text("ASK EACH TIME").tag(OutputRule.ask)
                }
                .labelsHidden()
                .deckPickerStyle(.segmented)
                Text("ONE FOLDER asks for the folder with the standard macOS picker, which the sandbox needs to grant access.")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Deck.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .deckPanel()
            NotificationToggle()
        }
    }

    /// Up to three built-in presets that exist on this Mac, with the current default first.
    private var starters: [(String, String, String)] {
        let all = model.presets.all.filter(\.isBuiltIn)
        var picked: [Preset] = []
        if let current = model.presets.preset(id: model.settings.defaultPresetID) { picked.append(current) }
        for p in all where picked.count < 3 && !picked.contains(where: { $0.id == p.id }) { picked.append(p) }
        return picked.map { ($0.id, $0.name, $0.summary) }
    }
}

private struct WaysInPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 12) {
            card("FINDER QUICK ACTION",
                 "Select files in Finder, then right-click › Quick Actions › Convert with Transcode. macOS asks you to switch it on in System Settings.") {
                Button("Open Extensions") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences")!)
                }
                .buttonStyle(.deckDark)
            }
            card("MENU BAR DROP", "Drop files on the menu bar icon. They convert with your current format, no window needed.") {
                Toggle("Show in menu bar", isOn: $settings.menuBarQuickDrop).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("DOCK AND KEYS").font(Deck.display(28))
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    GridRow { Text("Dock"); Text("drop files on the icon") }
                    GridRow { Text("⌘O"); Text("add files") }
                    GridRow { Text("⌘P"); Text("choose the format") }
                    GridRow { Text("⌘I"); Text("edit one file") }
                    GridRow { Text("⇧⌘↩"); Text("convert all") }
                }
                .font(.system(size: 13, design: .monospaced))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .deckPanel(padding: 16)
        }
    }

    private func card<A: View>(_ title: String, _ detail: String, @ViewBuilder action: () -> A) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(Deck.display(28))
                Text(detail).font(.system(size: 13, design: .monospaced)).foregroundStyle(Deck.inkSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            action()
        }
        .deckPanel(padding: 16)
    }
}

/// Opt-in notifications: explain first, then ask macOS only when switched on.
struct NotificationToggle: View {
    @Environment(AppModel.self) private var model
    @State private var denied = false

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Notify me when conversions finish", isOn: Binding(get: { settings.notifyWhenDone }, set: { on in
                if on {
                    Task {
                        let granted = await model.notifications.requestPermission()
                        settings.notifyWhenDone = granted
                        denied = !granted
                    }
                } else {
                    settings.notifyWhenDone = false
                }
            }))
            Text(denied ? "Notifications are off for Transcode. Allow them in System Settings › Notifications."
                        : "Turning this on asks macOS for permission once.")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Deck.inkSecondary)
        }
    }
}

extension View {
    func formLabel(_ title: LocalizedStringKey) -> some View {
        LabeledContent(title) { self }
    }
}
