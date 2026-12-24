import AppKit
import Foundation
import Observation
import TranscodeCore
import UniformTypeIdentifiers

enum SizeMode: Hashable {
    case quality
    case target(Double) // megabytes

    static let chips: [Double] = [8, 25, 50, 60, 100, 500]
}

/// Thread-safe holder so the scheduler's @Sendable work closure can read the latest capabilities.
nonisolated final class CapabilityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Capabilities?
    func get() -> Capabilities? { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ c: Capabilities?) { lock.lock(); value = c; lock.unlock() }
}

@Observable
final class QueueModel {
    var items: [JobItem] = []
    var selection: Set<JobID> = []
    var globalPresetID: String
    var sizeMode: SizeMode = .quality
    var customTargetMB: Double = 30
    private(set) var isRunning = false
    var scheduledStart: Date?
    var lastBatchSummary: String?
    var errorAlert: String?

    @ObservationIgnored let scheduler: JobScheduler
    @ObservationIgnored private let capsBox = CapabilityBox()
    @ObservationIgnored weak var app: AppModel?
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var batchFolder: URL?
    @ObservationIgnored private var scheduleTask: Task<Void, Never>?
    /// Files finished since Convert was pressed, for "2 of 5 converted".
    private(set) var completedInBatch = 0
    /// Last time each job's progress reached the UI (updates are coalesced to keep the main thread free).
    @ObservationIgnored private var lastProgressUI: [JobID: TimeInterval] = [:]

    private var queueURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Transcode/Queue.json")
    }

    init(defaultPresetID: String) {
        globalPresetID = defaultPresetID
        let box = capsBox
        let correction = SizeCorrectionStore()
        scheduler = JobScheduler(videoConcurrency: 1, otherConcurrency: 4) { request, control, progress in
            let caps: Capabilities
            if let c = box.get() { caps = c } else { caps = HardwareProbe.probe(); box.set(caps) }
            return try await JobRunner.run(request, capabilities: caps, control: control, sizeCorrection: correction,
                                           progress: progress)
        }
        Task { [weak self] in await self?.listen() }
    }

    func capabilitiesDidLoad(_ caps: Capabilities) {
        capsBox.set(caps)
        applyConcurrency()
    }

    func applyConcurrency() {
        guard let app else { return }
        let n = app.settings.videoConcurrency(capabilities: app.capabilities)
        Task { await scheduler.setConcurrency(video: n, other: 4) }
    }

    func apply(conditions c: SystemConditions) {
        guard let app else { return }
        let throttle = app.settings.coolDownWhenHot && c.shouldThrottle
        let efficient = app.settings.efficientOnBattery && c.lowPowerMode
        Task {
            await scheduler.setThrottled(throttle)
            await scheduler.setPowerEfficient(efficient)
        }
    }

    // MARK: - Derived

    var readyItems: [JobItem] { items.filter { $0.status == .ready && !$0.isUnsupported } }
    var activeItems: [JobItem] { items.filter { $0.status.isActive || $0.status == .queued } }
    var finishedItems: [JobItem] { items.filter { $0.status == .done } }
    var queueItems: [JobItem] { items.filter { $0.status != .done } }
    /// When this run of the app started: files finished since then stay visible in the queue.
    @ObservationIgnored let sessionStart = Date()
    /// Finished files the person cleared from the queue view (they stay in Finished).
    var clearedFromQueue: Set<JobID> = []
    /// What the Queue screen lists: everything still to do, then what finished during this session.
    var queueScreenItems: [JobItem] {
        items.filter { $0.status != .done || ($0.addedAt >= sessionStart && !clearedFromQueue.contains($0.id)) }
    }
    /// Files finished this session that the Queue screen still shows.
    var sessionFinishedItems: [JobItem] { queueScreenItems.filter { $0.status == .done } }

    /// Takes finished files off the Queue screen. They stay in Finished.
    func clearFinishedFromQueue() {
        clearedFromQueue.formUnion(sessionFinishedItems.map(\.id))
        selection.subtract(clearedFromQueue)
    }
    var selectedItems: [JobItem] { items.filter { selection.contains($0.id) } }
    var hasWork: Bool { !activeItems.isEmpty }

    var overallProgress: Double {
        let tracked = items.filter { $0.status.isActive || $0.status == .queued || ($0.status == .done && $0.progress != nil) }
        guard !tracked.isEmpty else { return 0 }
        return tracked.map(\.fractionComplete).reduce(0, +) / Double(tracked.count)
    }

    /// Nothing is moving: the whole queue is paused, or every file in it is.
    var isPaused: Bool { !isRunning || activeItems.allSatisfy { $0.status == .paused } }

    /// "6:42 PM", when the work ends. Nil while files still wait their turn, because nobody knows yet how long they take.
    var finishTime: String? {
        let active = activeItems
        guard isRunning, !active.contains(where: { [.queued, .paused, .waitingForFolder].contains($0.status) }),
              let eta = active.compactMap({ $0.progress?.etaSeconds }).max(), eta.isFinite, eta > 0 else { return nil }
        return Date().addingTimeInterval(eta).formatted(date: .omitted, time: .shortened)
    }

    /// The one line about the whole queue: "2 of 5 converted", "Converting, done about 6:42 PM".
    var workSummary: String {
        let total = completedInBatch + activeItems.count
        if isPaused {
            return total > 1 ? String(localized: "Paused · \(completedInBatch) of \(total) converted") : String(localized: "Paused")
        }
        let head = total > 1 ? String(localized: "\(completedInBatch) of \(total) converted") : String(localized: "Converting")
        return finishTime.map { String(localized: "\(head) · done about \($0)") } ?? head
    }

    #if DEBUG
    /// Lets the offscreen renders show the running state without converting anything.
    func setRunningForRender(_ on: Bool, completed: Int = 0) { isRunning = on; completedInBatch = completed }
    #endif

    var globalPreset: Preset? { app?.presets.preset(id: globalPresetID) }

    func effectivePreset(_ item: JobItem) -> Preset? {
        guard let app else { return nil }
        if let id = item.presetID, let p = app.presets.preset(id: id) { return p }
        if let g = globalPreset, g.acceptedInputs.contains(item.info?.kind ?? item.kind) { return g }
        switch item.info?.kind ?? item.kind {
        case .image: return app.presets.preset(id: "heic")
        case .audio: return app.presets.preset(id: "aac-256")
        default: return globalPreset ?? app.presets.preset(id: BuiltInPresets.defaultPresetID)
        }
    }

    /// Toolbar-level choices (target size or quality level) layered under the job's own overrides.
    func toolbarOverrides(_ item: JobItem, kind: OutputKind) -> JobOverrides {
        var o = item.overrides
        switch sizeMode {
        case .target(let mb):
            if o.targetSize == nil, [.video, .audio, .image].contains(kind) { o.targetSize = .megabytes(mb) }
        case .quality:
            if o.quality == nil, item.customSettings == nil, let q = app?.settings.qualityTier.quality { o.quality = q }
        }
        return o
    }

    func effectiveSettings(_ item: JobItem) -> EncodeSettings? {
        item.customSettings ?? effectivePreset(item)?.settings
    }

    // MARK: - Adding

    func add(urls: [URL]) {
        guard let app else { return }
        var collected = FileCollector.collect(urls)
        let presetFiles = collected.filter { $0.pathExtension.lowercased() == "transcodepreset" }
        collected.removeAll { presetFiles.contains($0) }
        for p in presetFiles { _ = try? app.presets.importFile(p) }
        let (media, sidecars) = MediaAnalyzer.matchSidecars(collected)
        // Ignore duplicates still waiting in the queue; a file converted earlier can be queued again.
        let existing = Set(items.filter { $0.status != .done }.flatMap(\.sources).map(\.standardizedFileURL))
        var added: [JobItem] = []
        for url in media where !existing.contains(url.standardizedFileURL) {
            let item = JobItem(sources: [url], sidecars: sidecars[url] ?? [], kind: MediaAnalyzer.guessKind(for: url))
            items.append(item)
            added.append(item)
            analyze(item)
        }
        if let first = added.first, selection.isEmpty { selection = [first.id] }
        persist()
    }

    func analyze(_ item: JobItem) {
        item.isAnalyzing = true
        let url = item.primaryURL
        let sidecars = item.sidecars
        let id = item.id
        Task {
            let info = try? await MediaAnalyzer.analyze(url, sidecars: sidecars) { fraction in
                Task { @MainActor in
                    guard let item = self.items.first(where: { $0.id == id }), item.isAnalyzing else { return }
                    item.prepareProgress = fraction
                }
            }
            item.prepareProgress = nil
            item.info = info ?? {
                var i = MediaInfo.placeholder(url: url, kind: .unsupported)
                i.unsupportedReason = UnsupportedReason(code: .unreadable, detail: "couldn't open")
                return i
            }()
            if let k = info?.kind { item.kind = k }
            item.isAnalyzing = false
            self.refreshPlanSummary(item)
            let hint: ThumbnailService.MediaKindHint? = switch item.kind {
            case .video: .video
            case .image: .image
            case .audio: .audio
            case .unsupported: nil
            }
            if let hint { item.thumbnail = await ThumbnailService.shared.thumbnail(for: url, kind: hint) }
        }
    }

    /// Recomputes the one-line plan ("1080p · 30 fps · HEVC · ~2.9 Mb/s") shown on cards.
    func refreshPlanSummary(_ item: JobItem) {
        guard let app, let info = item.info, info.kind != .unsupported, let caps = app.capabilities,
              let settings = effectiveSettings(item) else { item.planSummary = nil; return }
        let overrides = toolbarOverrides(item, kind: settings.kind)
        let s = settings.applying(overrides)
        if s.kind == .image || s.kind == .pdf || s.kind == .frame || s.kind == .animation || s.kind == .imageSequence {
            item.planSummary = describeNonMovie(s, info: info)
            return
        }
        item.planSummary = (try? SettingsResolver.resolve(settings: s, overrides: overrides, info: info, capabilities: caps,
                                                          allowSoftware: app.settings.allowSoftwareEncoding))?.summary
            ?? (s.targetSize != nil ? "Too long for this size — trim it or raise the target" : nil)
    }

    private func describeNonMovie(_ s: EncodeSettings, info: MediaInfo) -> String {
        switch s.kind {
        case .image: "\(s.image.format.displayName) · quality \(Int(s.image.quality * 100))%" + (s.image.maxPixelSize.map { " · ≤\($0) px" } ?? "")
        case .animation: "\(s.animation.format.displayName) · \(Int(s.animation.fps)) fps · \(s.animation.maxWidth) px"
        case .imageSequence: "\(s.image.format.displayName) frames"
        case .frame: "\(s.image.format.displayName) still"
        case .pdf: "PDF"
        default: ""
        }
    }

    func refreshAllSummaries() { items.forEach(refreshPlanSummary) }

    // MARK: - Where files go

    /// Where a file will be saved and under what name, shown before it's converted.
    struct OutputPreview: Equatable {
        /// The folder's name ("Desktop"), or nil when the folder is chosen at convert time.
        var folder: String?
        /// The new file's name with its extension.
        var fileName: String
        var replacesOriginal = false
    }

    func outputPreview(_ item: JobItem) -> OutputPreview? {
        guard let app, let preset = effectivePreset(item) else { return nil }
        let s = effectiveSettings(item) ?? preset.settings
        let source = item.primaryURL
        let base = source.deletingPathExtension().lastPathComponent
        let ext: String = switch s.kind {
        case .image, .frame: s.image.format.fileExtension
        case .animation: s.animation.format.fileExtension
        case .imageSequence: ""
        case .pdf: "pdf"
        default: s.container.fileExtension
        }
        let rule = app.settings.outputRule
        var name = rule == .replaceOriginal ? base : NamingTemplate.render(app.settings.namingTemplate, .init(name: base, preset: preset.name))
        if s.kind == .imageSequence { name += " frames" }
        let fileName = ext.isEmpty ? name : "\(name).\(ext)"
        let sourceFolder = FileManager.default.displayName(atPath: source.deletingLastPathComponent().path)
        switch rule {
        case .sameFolder: return OutputPreview(folder: sourceFolder, fileName: fileName)
        case .replaceOriginal: return OutputPreview(folder: sourceFolder, fileName: fileName, replacesOriginal: true)
        case .ask: return OutputPreview(folder: nil, fileName: fileName)
        case .fixedFolder:
            let folder = app.settings.fixedFolderPath.map { FileManager.default.displayName(atPath: $0) }
            return OutputPreview(folder: folder, fileName: fileName)
        }
    }

    // MARK: - Editing

    func setPreset(_ id: String?, for ids: Set<JobID>) {
        for item in items where ids.contains(item.id) {
            item.presetID = id
            item.customSettings = nil
            refreshPlanSummary(item)
        }
        persist()
    }

    /// Removes jobs from the list (never touches files on disk). Undoable with ⌘Z.
    func remove(_ ids: Set<JobID>, undoManager: UndoManager? = nil) {
        let removed = items.enumerated().filter { ids.contains($0.element.id) }.map { (index: $0.offset, item: $0.element) }
        guard !removed.isEmpty else { return }
        for id in ids { Task { await scheduler.remove(id) } }
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        persist()
        registerUndo(restoring: removed, with: undoManager ?? NSApp.keyWindow?.undoManager ?? NSApp.mainWindow?.undoManager)
    }

    private func registerUndo(restoring removed: [(index: Int, item: JobItem)], with undoManager: UndoManager?) {
        guard let undoManager else { return }
        let entries = removed
        undoManager.registerUndo(withTarget: self) { queue in
            MainActor.assumeIsolated { queue.restore(entries, undoManager: undoManager) }
        }
        let n = removed.count
        undoManager.setActionName(n == 1 ? String(localized: "Remove File") : String(localized: "Remove \(n) Files"))
    }

    /// Puts removed jobs back where they were. Jobs that were in flight come back ready to convert again.
    private func restore(_ entries: [(index: Int, item: JobItem)], undoManager: UndoManager) {
        for entry in entries.sorted(by: { $0.index < $1.index }) {
            let item = entry.item
            if !item.status.isFinished && item.status != .ready {
                item.status = .ready
                item.progress = nil
            }
            items.insert(item, at: min(entry.index, items.count))
        }
        let ids = Set(entries.map(\.item.id))
        selection = ids
        persist()
        // Redo removes them again.
        undoManager.registerUndo(withTarget: self) { queue in
            MainActor.assumeIsolated { queue.remove(ids, undoManager: undoManager) }
        }
    }

    func selectAll(in visible: [JobItem]) {
        selection = Set(visible.map(\.id))
    }

    /// Clears the Completed list (successful jobs only; failed/cancelled stay in the queue to retry).
    func clearFinished() {
        let done = Set(items.filter { $0.status == .done }.map(\.id))
        remove(done)
    }

    func move(from offsets: IndexSet, to destination: Int) {
        items.move(fromOffsets: offsets, toOffset: destination)
        let order = items.map(\.id)
        Task { await scheduler.move(order, to: 0) }
        persist()
    }

    func move(_ id: JobID, before target: JobID) {
        guard let from = items.firstIndex(where: { $0.id == id }), let to = items.firstIndex(where: { $0.id == target }), from != to else { return }
        let item = items.remove(at: from)
        items.insert(item, at: to > from ? to - 1 : to)
        let order = items.map(\.id)
        Task { await scheduler.move(order, to: 0) }
        persist()
    }

    /// Combines the selected videos into one job.
    func mergeSelected() {
        let videos = selectedItems.filter { ($0.info?.kind ?? $0.kind) == .video }
        guard videos.count > 1 else { return }
        let merged = JobItem(sources: videos.flatMap(\.sources), kind: .video)
        merged.info = videos.first?.info
        merged.info?.duration = videos.compactMap { $0.info?.duration }.reduce(0, +)
        merged.thumbnail = videos.first?.thumbnail
        merged.isAnalyzing = false
        merged.displayNameOverride = String(localized: "Merged · \(videos.count) clips")
        merged.presetID = effectivePreset(videos[0])?.id
        items.append(merged)
        selection = [merged.id]
        refreshPlanSummary(merged)
        persist()
    }

    /// Stitches the selected images into one PDF job.
    func stitchSelectedIntoPDF() {
        let images = selectedItems.filter { ($0.info?.kind ?? $0.kind) == .image }
        guard !images.isEmpty else { return }
        let job = JobItem(sources: images.flatMap(\.sources), kind: .image)
        job.info = images.first?.info
        job.thumbnail = images.first?.thumbnail
        job.isAnalyzing = false
        job.presetID = "pdf"
        job.displayNameOverride = String(localized: "PDF · \(images.count) pages")
        items.append(job)
        selection = [job.id]
        refreshPlanSummary(job)
        persist()
    }

    // MARK: - Running

    func convertAll() async {
        let ids = items.filter { $0.status == .ready || $0.status == .failed || $0.status == .cancelled }.map(\.id)
        await convert(ids)
    }

    func convert(_ ids: [JobID]) async {
        guard let app else { return }
        let targets = items.filter { ids.contains($0.id) && $0.status.canConvert && !$0.isUnsupported && !$0.isAnalyzing }
        guard !targets.isEmpty else { return }

        if app.settings.outputRule == .replaceOriginal && !app.settings.confirmedReplaceOriginal {
            app.alert = AppAlert(
                title: String(localized: "Replace the originals?"),
                message: String(localized: "Each original moves to the Trash after its conversion succeeds. You can put it back from the Trash if you need to."),
                confirm: String(localized: "Replace Originals"), cancel: String(localized: "Cancel"), destructive: true
            ) { [weak self] in
                app.settings.confirmedReplaceOriginal = true
                Task { await self?.convert(ids) }
            }
            return
        }
        batchFolder = nil
        if app.settings.outputRule == .ask {
            guard let folder = await app.folders.chooseFolder(message: String(localized: "Choose where to save the converted files.")) else { return }
            batchFolder = folder
        }

        completedInBatch = 0
        for item in targets {
            guard let dest = await destination(for: item) else {
                item.status = .failed
                item.failure = TranscodeFailure(message: String(localized: "Choose a folder Transcode can save into, then try again."))
                continue
            }
            guard let req = request(for: item, destination: dest) else { continue }
            item.failure = nil
            item.result = nil
            item.progress = nil
            if await scheduler.request(item.id) != nil {
                await scheduler.update(req)
                await scheduler.retry(item.id)
            } else {
                await scheduler.enqueue(req)
            }
        }
        await scheduler.start()
        beginActivity()
    }

    func request(for item: JobItem, destination: OutputDestination) -> JobRequest? {
        guard let app, var preset = effectivePreset(item) else { return nil }
        if let custom = item.customSettings {
            preset.settings = custom
            preset.id = "custom"
            preset.name = preset.name + " (custom)"
        }
        let o = toolbarOverrides(item, kind: preset.settings.kind)
        return JobRequest(id: item.id, sources: item.sources, sidecars: item.sidecars, preset: preset, overrides: o,
                          destination: destination, allowSoftware: app.settings.allowSoftwareEncoding)
    }

    private func destination(for item: JobItem) async -> OutputDestination? {
        guard let app else { return nil }
        let template = app.settings.namingTemplate
        let sourceFolder = item.primaryURL.deletingLastPathComponent()
        switch app.settings.outputRule {
        case .sameFolder:
            guard await app.folders.ensureWritable(sourceFolder) else { return nil }
            return OutputDestination(folder: sourceFolder, template: template)
        case .replaceOriginal:
            guard await app.folders.ensureWritable(sourceFolder) else { return nil }
            return OutputDestination(folder: sourceFolder, template: template, replaceOriginal: true)
        case .ask:
            guard let f = batchFolder else { return nil }
            return OutputDestination(folder: f, template: template)
        case .fixedFolder:
            if let data = app.settings.fixedFolderBookmark, let url = FolderAccess.resolveFileBookmark(data), app.folders.canWrite(url) {
                return OutputDestination(folder: url, template: template)
            }
            guard let url = await app.folders.chooseFolder(message: String(localized: "Choose the folder Transcode should always save into.")) else { return nil }
            app.settings.fixedFolderBookmark = FolderAccess.fileBookmark(url)
            app.settings.fixedFolderPath = url.path
            return OutputDestination(folder: url, template: template)
        }
    }

    func pauseAll() async { await scheduler.pauseAll() }
    func resumeAll() async { await scheduler.start() }
    func cancelAll() async { await scheduler.cancelAll() }
    func pause(_ id: JobID) async { await scheduler.pause(id) }
    func resume(_ id: JobID) async { await scheduler.resume(id) }
    func cancel(_ id: JobID) async { await scheduler.cancel(id) }

    func retry(_ id: JobID, software: Bool) async {
        guard let item = items.first(where: { $0.id == id }) else { return }
        item.failure = nil
        if software { app?.settings.allowSoftwareEncoding = true }
        await scheduler.retry(id, forceSoftware: software)
        await scheduler.start()
        beginActivity()
    }

    /// "Start at…" scheduling.
    func schedule(at date: Date?) {
        scheduleTask?.cancel()
        scheduledStart = date
        guard let date else { return }
        scheduleTask = Task { [weak self] in
            let delay = date.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self else { return }
            self.scheduledStart = nil
            await self.convertAll()
        }
    }

    // MARK: - Scheduler events

    private func listen() async {
        for await event in scheduler.events {
            handle(event)
        }
    }

    private func handle(_ event: SchedulerEvent) {
        switch event {
        case .added, .removed, .order:
            break
        case .running(let on):
            isRunning = on
        case .drained:
            isRunning = false
            finishBatch()
        case .state(let id, let state):
            guard let item = items.first(where: { $0.id == id }) else { return }
            apply(state, to: item)
        }
    }

    private func apply(_ state: JobState, to item: JobItem) {
        switch state {
        case .queued: item.status = .queued
        case .analyzing: item.status = .analyzing
        case .running(let p):
            if item.status != .running { item.status = .running }
            // ~5 UI updates per second per job, or whenever progress moves by 1 %.
            let now = ProcessInfo.processInfo.systemUptime
            let last = lastProgressUI[item.id] ?? 0
            let moved = abs(p.fraction - (item.progress?.fraction ?? 0)) >= 0.01
            if item.progress == nil || moved || now - last >= 0.2 || p.pass != item.progress?.pass {
                item.progress = p
                lastProgressUI[item.id] = now
            }
        case .paused(let p):
            item.status = .paused
            item.progress = p
        case .finalizing: item.status = .finalizing
        case .waitingForFolderAccess(let folder):
            item.status = .waitingForFolder
            Task {
                if await app?.folders.ensureWritable(folder) == true {
                    await scheduler.retry(item.id)
                    await scheduler.start()
                } else {
                    item.status = .failed
                    item.failure = TranscodeFailure(TranscodeError.outputNotWritable(folder: folder))
                }
            }
        case .done(let r):
            lastProgressUI[item.id] = nil
            item.status = .done
            if app?.sidebarSelection == .queue { selection.remove(item.id) }
            item.result = r
            item.progress = JobProgress(fraction: 1)
            completedInBatch += 1
            app?.notifications.jobFinished(item: item)
            persist()
        case .failed(let f):
            item.status = .failed
            item.failure = f
            persist()
        case .cancelled:
            item.status = .cancelled
            item.progress = nil
            persist()
        }
    }

    private func finishBatch() {
        endActivity()
        guard let app else { return }
        app.updater.queueBecameIdle()
        guard completedInBatch > 0 else { return }
        let n = completedInBatch
        completedInBatch = 0
        lastBatchSummary = n == 1 ? String(localized: "1 file converted") : String(localized: "\(n) files converted")
        if app.settings.playSound { NSSound(named: "Glass")?.play() }
        app.notifications.batchFinished(count: n)
        switch app.settings.afterConversion {
        case .nothing: break
        case .revealInFinder:
            let urls = finishedItems.compactMap { $0.result?.outputURL }.suffix(n)
            NSWorkspace.shared.activateFileViewerSelecting(Array(urls))
        case .quit:
            NSApp.terminate(nil)
        }
    }

    /// Keeps the Mac from idle-sleeping mid-conversion; released when the queue drains.
    private func beginActivity() {
        guard activity == nil, app?.settings.keepAwakeWhileConverting ?? true else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "Converting media")
    }

    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
    }

    // MARK: - Persistence

    func persist() {
        let snaps = items.map(JobItemSnapshot.init)
        try? FileManager.default.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snaps) { try? data.write(to: queueURL, options: .atomic) }
    }

    func restore() {
        guard let data = try? Data(contentsOf: queueURL), let snaps = try? JSONDecoder().decode([ReadableSnapshot].self, from: data) else { return }
        let restored = snaps.compactMap { $0.value?.makeItem() }
        items = restored
        var resume: [JobID] = []
        for item in restored {
            if item.status == .queued {
                item.status = .ready
                resume.append(item.id)
                AtomicOutput.cleanStalePartials(in: item.primaryURL.deletingLastPathComponent())
                if app?.settings.outputRule == .fixedFolder, let path = app?.settings.fixedFolderPath {
                    AtomicOutput.cleanStalePartials(in: URL(fileURLWithPath: path, isDirectory: true))
                }
            }
            analyze(item)
        }
        if !resume.isEmpty {
            Task {
                // Wait for analysis before restarting interrupted jobs.
                try? await Task.sleep(for: .milliseconds(600))
                await self.convert(resume)
            }
        }
    }
}
