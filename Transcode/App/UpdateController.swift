import Foundation
import Observation
import Sparkle

/// Sparkle 2, wired for SwiftUI. Sparkle is the only code in Transcode that touches the network.
@Observable
final class UpdateController {
    @ObservationIgnored private var controller: SPUStandardUpdaterController!
    @ObservationIgnored private let delegate = UpdaterDelegate()
    @ObservationIgnored private var pendingInstall: (() -> Void)?

    var availableVersion: String?
    var lastCheck: Date?
    var installWaitingForQueue = false

    /// True while conversions run; installs are postponed until the queue is idle.
    @ObservationIgnored var isBusy: () -> Bool = { false }

    init() {
        delegate.owner = self
        controller = SPUStandardUpdaterController(startingUpdater: !Self.isRunningTests, updaterDelegate: delegate,
                                                  userDriverDelegate: nil)
        lastCheck = controller.updater.lastUpdateCheckDate
    }

    static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.arguments.contains("-uiTesting")
    }

    var updater: SPUUpdater { controller.updater }
    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
        lastCheck = Date()
    }

    var automaticallyChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var automaticallyDownloads: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    /// Beta versions (tags like v1.4.0-beta.1) come from Macloving's "beta" channel. Same key as MaclovingKit.
    var betaUpdates: Bool = UserDefaults.standard.bool(forKey: "macloving.betaUpdates") {
        didSet { UserDefaults.standard.set(betaUpdates, forKey: "macloving.betaUpdates") }
    }

    var checkInterval: TimeInterval {
        get { controller.updater.updateCheckInterval }
        set { controller.updater.updateCheckInterval = newValue }
    }

    var feedURL: String {
        controller.updater.feedURL?.absoluteString ?? (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? "—")
    }

    /// Called by the queue when the last job finishes.
    func queueBecameIdle() {
        guard let install = pendingInstall else { return }
        pendingInstall = nil
        installWaitingForQueue = false
        install()
    }

    fileprivate func found(version: String) { availableVersion = version }

    fileprivate func postpone(_ install: @escaping () -> Void) -> Bool {
        guard isBusy() else { return false }
        pendingInstall = install
        installWaitingForQueue = true
        return true
    }
}

private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    weak var owner: UpdateController?

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        MainActor.assumeIsolated { owner?.betaUpdates == true ? ["beta"] : [] }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor [weak self] in self?.owner?.found(version: version) }
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        nonisolated(unsafe) let handler = installHandler
        return MainActor.assumeIsolated { owner?.postpone(handler) ?? false }
    }
}
