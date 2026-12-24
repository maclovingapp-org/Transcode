import AppKit
import Foundation
import Observation
import TranscodeCore
import UserNotifications

/// Root state shared by every scene.
@Observable
final class AppModel {
    static let shared = AppModel()

    let settings: AppSettings
    let presets: PresetStore
    let folders: FolderAccess
    let updater: UpdateController
    let notifications: NotificationService
    let queue: QueueModel

    var capabilities: Capabilities?
    var conditions: SystemConditions = .current
    var showCapabilities = false
    var showMergeSheet = false
    var unsupportedItem: JobItem?
    var compareItem: JobItem?
    var showPreview = false
    /// The format sheet: every preset, and whether to aim for quality or a size limit.
    var showFormatSheet = false
    var sidebarSelection: SidebarItem = .queue
    var isDropTargeted = false
    /// Which tab the side panel shows on the Queue screen.
    var inspectorTab: InspectorTab = .details
    /// A question or notice for the main window (or Settings), shown as a standard alert.
    var alert: AppAlert?

    enum SidebarItem: String, Hashable, CaseIterable {
        case queue, completed, presets
    }

    enum InspectorTab: String, Hashable, CaseIterable {
        case details, edit
    }

    /// Shows the side panel on the Edit tab for the selected file.
    func editSelectedFile() {
        sidebarSelection = .queue
        inspectorTab = .edit
        settings.inspectorVisible = true
    }

    /// Hosting the unit tests: no windows, menu bar item, services or saved queue.
    static let isUnitTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    static let isUITesting = ProcessInfo.processInfo.arguments.contains("-uiTesting")

    init() {
        if Self.isUITesting, let domain = Bundle.main.bundleIdentifier, ProcessInfo.processInfo.arguments.contains("-resetState") {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        settings = AppSettings()
        presets = PresetStore()
        folders = FolderAccess()
        updater = UpdateController()
        notifications = NotificationService(settings: settings)
        queue = QueueModel(defaultPresetID: settings.defaultPresetID)
        queue.app = self
        updater.isBusy = { [weak queue] in queue?.hasWork ?? false }
        #if DEBUG
        let skipRestore = DesignRender.isEnabled // renders never see (or save over) the real queue
        #else
        let skipRestore = false
        #endif
        if !Self.isUITesting && !Self.isUnitTesting && !skipRestore { queue.restore() }
        // Rewrapped MKV/WebM copies not used for a few days.
        Task.detached(priority: .background) { ForeignMedia.pruneCache() }
        loadCapabilities()
        observeSystem()
        #if DEBUG
        if SnapshotTour.isEnabled {
            SnapshotTour.run(self)
        }
        if DesignRender.isEnabled {
            DesignRender.run(self)
        }
        #endif
    }

    private var capsCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!.appendingPathComponent("Capabilities.json")
    }

    /// Cached probe for instant launch; re-probed in the background (and on wake).
    func loadCapabilities(forceRefresh: Bool = false) {
        if !forceRefresh, let cached = CapabilityCache.load(from: capsCacheURL) {
            setCapabilities(cached)
        }
        let url = capsCacheURL
        Task.detached(priority: .utility) {
            let caps = HardwareProbe.probe()
            CapabilityCache.save(caps, to: url)
            await MainActor.run { [weak self] in self?.setCapabilities(caps) }
        }
    }

    private func setCapabilities(_ caps: Capabilities) {
        guard caps != capabilities else { return }
        capabilities = caps
        presets.capabilities = caps
        queue.capabilitiesDidLoad(caps)
        queue.refreshAllSummaries()
    }

    private func observeSystem() {
        Task { [weak self] in
            for await c in SystemMonitor.conditions() {
                guard let self else { return }
                self.conditions = c
                self.queue.apply(conditions: c)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadCapabilities(forceRefresh: true) }
        }
    }

    /// The job the inspector and preview act on: the selection within the section being shown.
    var focusedItem: JobItem? {
        let visible: [JobItem] = switch sidebarSelection {
        case .queue: queue.items
        case .completed: queue.finishedItems
        case .presets: []
        }
        if let selected = visible.first(where: { queue.selection.contains($0.id) }) { return selected }
        return visible.count == 1 ? visible.first : nil
    }

    var isRunningCool: Bool { settings.coolDownWhenHot && conditions.shouldThrottle && queue.hasWork }

    // MARK: - Opening files

    /// The file picker that is open now, if any.
    @ObservationIgnored private weak var openFilesPanel: NSOpenPanel?

    func openPanel(folders: Bool = false) {
        // A second click (or a double click) brings the open picker forward instead of opening another.
        if let open = openFilesPanel, open.isVisible {
            open.makeKeyAndOrderFront(nil)
            return
        }
        let panel = NSOpenPanel()
        openFilesPanel = panel
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = folders
        panel.canChooseFiles = !folders
        panel.allowedContentTypes = folders ? [.folder] : [.movie, .audio, .image, .item]
        panel.message = folders ? String(localized: "Choose a folder of media to convert.") : String(localized: "Choose videos, audio or images to convert.")
        panel.prompt = String(localized: "Add")
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            MainActor.assumeIsolated { self?.open(urls) }
        }
    }

    func open(_ urls: [URL]) {
        queue.add(urls: urls)
        sidebarSelection = .queue
        NSDocumentController.shared.noteNewRecentDocumentURL(urls.first ?? URL(fileURLWithPath: "/"))
        if let bad = queue.items.last(where: { $0.isUnsupported && urls.contains($0.primaryURL) }), urls.count == 1 {
            unsupportedItem = bad
        }
    }

    /// transcode://preset?id=smart-hevc · transcode://convert · transcode://capabilities · transcode://open
    func handle(url: URL) {
        guard url.scheme == "transcode" else { open([url]); return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        switch url.host() {
        case "preset":
            if let id = items.first(where: { $0.name == "id" })?.value, presets.preset(id: id) != nil { queue.globalPresetID = id }
        case "convert":
            Task { await queue.convertAll() }
        case "capabilities":
            showCapabilities = true
        default:
            NSApp.activate()
        }
    }
}

/// Completion notifications — strictly opt-in. Permission is requested only when the user turns them on.
@MainActor
final class NotificationService {
    private let settings: AppSettings

    init(settings: AppSettings) { self.settings = settings }

    /// Called from the Settings toggle, after we've explained why.
    func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func jobFinished(item: JobItem) {}

    func batchFinished(count: Int) {
        guard settings.notifyWhenDone, !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Conversions finished")
        content.body = count == 1 ? String(localized: "1 file is ready.") : String(localized: "\(count) files are ready.")
        content.sound = settings.playSound ? .default : nil
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
