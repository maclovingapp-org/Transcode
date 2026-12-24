import AppKit
import MaclovingOnboarding
import SwiftUI
import TranscodeCore

/// Transcode's first-run welcome, drawn by the shared Macloving template in the app's own dark style. Transcode supplies only
/// the pages. Return continues, Esc skips, and it can be reopened from Help and Settings.
@MainActor
enum TranscodeOnboarding {
    private static let version = 1

    /// Shows the welcome the first time Transcode opens. People who finished an earlier welcome don't see it again.
    static func showIfNeeded(_ model: AppModel) {
        if model.settings.hasCompletedOnboarding { OnboardingRecord().markShown(version: version) }
        MaclovingOnboarding.showIfNeeded(version: version, style: style, pages: { pages(model) }, onFinish: { _ in finished(model) })
    }

    /// Help › Welcome to Transcode, and Settings › Advanced. The template always opens on its first page.
    static func show(_ model: AppModel, startPage: Int = 0) {
        MaclovingOnboarding.show(version: version, style: style, pages: { pages(model) }, onFinish: { _ in finished(model) })
    }

    /// Design review: every page as PNGs in `dir`.
    static func writeSnapshots(to dir: URL, model: AppModel) {
        _ = try? MaclovingOnboarding.writeSnapshots(style: style, to: dir, pages: { pages(model) })
    }

    /// Charcoal and blue, like the rest of the app. Layout, keyboard and flow stay the template's.
    private static var style: OnboardingStyle {
        var style = OnboardingStyle()
        style.accent = Studio.tint
        style.groupBackground = Studio.well
        style.separator = Studio.hairline
        style.cornerRadius = 8
        style.background = AnyView(Studio.pane)
        style.primaryButton = OnboardingButtonStyle(MainActionStyle())
        style.secondaryButton = OnboardingButtonStyle(BarButtonStyle())
        style.colorScheme = .dark
        return style
    }

    private static func finished(_ model: AppModel) {
        model.settings.hasCompletedOnboarding = true
    }

    @OnboardingBuilder
    static func pages(_ model: AppModel) -> [OnboardingPage] {
        OnboardingPage.welcome(
            title: "Welcome to Transcode",
            message: "Make videos, music and photos smaller or change their format, right on your Mac.",
            items: [
                OnboardingItem(symbol: "bolt", title: "Fast", detail: "Uses the media engine built into your Mac."),
                OnboardingItem(symbol: "lock", title: "Private", detail: "Files are converted on this Mac and never uploaded."),
                OnboardingItem(symbol: "doc.on.doc", title: "Safe", detail: "Your originals stay as they are unless you choose to replace them."),
            ]
        )
        OnboardingPage.features(
            title: "Three steps",
            symbol: OnboardingSymbol("arrow.triangle.2.circlepath"),
            items: [
                OnboardingItem(symbol: "plus.rectangle.on.folder", title: "Add files", detail: "Drop them on the window or the Dock icon, or press ⌘O."),
                OnboardingItem(symbol: "film", title: "Choose a format", detail: "Pick one for every file, or set a size limit such as 25 MB."),
                OnboardingItem(symbol: "arrow.trianglehead.2.clockwise", title: "Convert", detail: "Press Convert. The side panel shows where each new file is saved."),
            ]
        )
        OnboardingPage.custom(
            id: "setup",
            title: "Set up the basics",
            message: "You can change these any time at the top of the Queue or in Settings.",
            symbol: OnboardingSymbol("gearshape", tint: .gray)
        ) {
            OnboardingSetup().environment(model)
        }
        OnboardingPage.done(
            title: "You're ready",
            items: [
                OnboardingItem(symbol: "slider.horizontal.3", title: "Change one file", detail: "Select it and choose Edit in the side panel, or press ⌘E."),
                OnboardingItem(symbol: "contextualmenu.and.cursorarrow", title: "Convert from Finder", detail: "Select files, then Quick Actions › Convert with Transcode."),
                OnboardingItem(symbol: "questionmark.circle", title: "See what this Mac can do", detail: "Help › What can Transcode convert?"),
            ],
            finishTitle: "Start Converting"
        )
    }
}

/// Where converted files go, the starting format, and notifications.
private struct OnboardingSetup: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var settings = model.settings
        VStack(alignment: .leading, spacing: 14) {
            LabeledContent("Save converted files") {
                Picker("Save converted files", selection: $settings.outputRule) {
                    Text("Next to the original").tag(OutputRule.sameFolder)
                    Text("In a folder I choose").tag(OutputRule.fixedFolder)
                    Text("Ask every time").tag(OutputRule.ask)
                }
                .labelsHidden()
                .fixedSize()
            }
            LabeledContent("Starting format") {
                PresetPicker(target: .defaultPreset)
                    .labelsHidden()
                    .fixedSize()
            }
            Divider()
            NotificationToggle()
        }
        .frame(maxWidth: 440, alignment: .leading)
        .tint(Studio.tint)
    }
}

/// Opt-in notifications: explain first, then ask macOS only when switched on.
struct NotificationToggle: View {
    @Environment(AppModel.self) private var model
    @State private var denied = false

    var body: some View {
        @Bindable var settings = model.settings
        Toggle(isOn: Binding(get: { settings.notifyWhenDone }, set: { on in
            if on {
                Task {
                    let granted = await model.notifications.requestPermission()
                    settings.notifyWhenDone = granted
                    denied = !granted
                }
            } else {
                settings.notifyWhenDone = false
            }
        })) {
            Text("Notify me when conversions finish")
            Text(denied ? "Notifications are off for Transcode. Allow them in System Settings › Notifications."
                        : "Turning this on asks macOS for permission once.")
        }
    }
}
