import Foundation

public enum SchedulerEvent: Sendable, Hashable {
    case added(JobRequest)
    case removed(JobID)
    case state(JobID, JobState)
    case order([JobID])
    case running(Bool)
    /// Nothing queued or running any more.
    case drained
}

/// Runs one job. Injected so the app can wrap security-scoped access and tests can fake work.
public typealias JobWork = @Sendable (JobRequest, JobControl, @escaping @Sendable (JobProgress) -> Void) async throws -> JobResult

/// Owns the queue: order, state machine, concurrency, pause/resume/cancel/retry and persistence.
public actor JobScheduler {
    public struct Snapshot: Codable, Sendable {
        public var order: [JobID]
        public var requests: [JobRequest]
        public var states: [JobID: JobState]
    }

    private var order: [JobID] = []
    private var requests: [JobID: JobRequest] = [:]
    private var states: [JobID: JobState] = [:]
    private var controls: [JobID: JobControl] = [:]
    private var tasks: [JobID: Task<Void, Never>] = [:]
    private var lastProgress: [JobID: JobProgress] = [:]
    private var isStarted = false
    private var videoLimit: Int
    private var otherLimit: Int
    private var throttled = false
    private var powerEfficient = false
    private let work: JobWork
    private let persistenceURL: URL?

    public nonisolated let events: AsyncStream<SchedulerEvent>
    private let continuation: AsyncStream<SchedulerEvent>.Continuation

    public init(videoConcurrency: Int, otherConcurrency: Int = 4, persistenceURL: URL? = nil, work: @escaping JobWork) {
        videoLimit = max(1, videoConcurrency)
        otherLimit = max(1, otherConcurrency)
        self.work = work
        self.persistenceURL = persistenceURL
        (events, continuation) = AsyncStream.makeStream(of: SchedulerEvent.self, bufferingPolicy: .unbounded)
    }

    // MARK: Queries

    public func state(of id: JobID) -> JobState? { states[id] }
    public func request(_ id: JobID) -> JobRequest? { requests[id] }
    public var queueOrder: [JobID] { order }
    public var running: Bool { isStarted }
    public var activeCount: Int { tasks.count }

    public func snapshot() -> Snapshot {
        Snapshot(order: order, requests: order.compactMap { requests[$0] }, states: states)
    }

    // MARK: Queue editing

    public func enqueue(_ request: JobRequest, start: Bool = false) {
        guard requests[request.id] == nil else { return }
        requests[request.id] = request
        order.append(request.id)
        states[request.id] = .queued
        continuation.yield(.added(request))
        continuation.yield(.state(request.id, .queued))
        if start { isStarted = true; continuation.yield(.running(true)) }
        persist()
        pump()
    }

    /// Replaces the settings of a job that hasn't started.
    public func update(_ request: JobRequest) {
        guard let s = states[request.id], !s.isActive else { return }
        requests[request.id] = request
        persist()
    }

    public func remove(_ id: JobID) {
        cancel(id)
        requests[id] = nil
        states[id] = nil
        order.removeAll { $0 == id }
        controls[id] = nil
        continuation.yield(.removed(id))
        persist()
    }

    public func removeFinished() {
        for id in order where states[id]?.isTerminal == true { remove(id) }
    }

    /// Moves jobs to a new position (user reorder = priority).
    public func move(_ ids: [JobID], to index: Int) {
        let moving = order.filter { ids.contains($0) }
        var rest = order.filter { !ids.contains($0) }
        let clamped = max(0, min(index, rest.count))
        rest.insert(contentsOf: moving, at: clamped)
        order = rest
        continuation.yield(.order(order))
        persist()
    }

    // MARK: Running

    public func start() {
        isStarted = true
        continuation.yield(.running(true))
        for (id, c) in controls where c.isPaused {
            c.resume()
            if let p = lastProgress[id] { setState(id, .running(p)) }
        }
        pump()
    }

    /// Global pause: pauses running jobs and stops launching new ones.
    public func pauseAll() {
        isStarted = false
        continuation.yield(.running(false))
        for (id, c) in controls where tasks[id] != nil {
            c.pause()
            setState(id, .paused(lastProgress[id] ?? JobProgress()))
        }
    }

    public func pause(_ id: JobID) {
        guard let c = controls[id], tasks[id] != nil else { return }
        c.pause()
        setState(id, .paused(lastProgress[id] ?? JobProgress()))
    }

    public func resume(_ id: JobID) {
        guard let c = controls[id], tasks[id] != nil else { return }
        c.resume()
        setState(id, .running(lastProgress[id] ?? JobProgress()))
        if !isStarted { isStarted = true; continuation.yield(.running(true)) }
    }

    public func cancel(_ id: JobID) {
        if let c = controls[id], tasks[id] != nil {
            c.cancel()
        } else if let s = states[id], !s.isTerminal {
            setState(id, .cancelled)
            // The last waiting job is gone: nothing else will report the end of the batch.
            reportIfDrained()
        }
    }

    public func cancelAll() {
        for id in order { cancel(id) }
    }

    /// Re-queues a finished/failed/cancelled job, optionally forcing the software encoder.
    public func retry(_ id: JobID, forceSoftware: Bool = false) {
        guard var r = requests[id], let s = states[id], s.isTerminal || isWaiting(s) else { return }
        if forceSoftware {
            r.forceSoftware = true
            r.allowSoftware = true
        }
        requests[id] = r
        setState(id, .queued)
        persist()
        pump()
    }

    public func setConcurrency(video: Int, other: Int? = nil) {
        videoLimit = max(1, min(8, video))
        if let other { otherLimit = max(1, min(16, other)) }
        pump()
    }

    /// Thermal serious/critical or Low Power Mode: one job at a time, efficient encoder settings.
    public func setThrottled(_ on: Bool) {
        throttled = on
        setPowerEfficient(on || powerEfficient)
        pump()
    }

    public func setPowerEfficient(_ on: Bool) {
        powerEfficient = on
        for c in controls.values { c.prefersPowerEfficiency = on || throttled }
    }

    private func isWaiting(_ s: JobState) -> Bool {
        if case .waitingForFolderAccess = s { return true }
        return false
    }

    private static func isVideoLike(_ r: JobRequest) -> Bool {
        switch r.preset.settings.kind {
        case .video, .audio, .animation, .imageSequence: true
        case .image, .pdf, .frame, .contactSheet: false
        }
    }

    private func pump() {
        guard isStarted else { return }
        let limitV = throttled ? 1 : videoLimit
        let limitO = throttled ? 2 : otherLimit
        var runningV = tasks.keys.compactMap { requests[$0] }.filter(Self.isVideoLike).count
        var runningO = tasks.count - runningV
        for id in order {
            guard case .queued = states[id], let r = requests[id], tasks[id] == nil else { continue }
            let video = Self.isVideoLike(r)
            if video ? runningV >= limitV : runningO >= limitO { continue }
            launch(r)
            if video { runningV += 1 } else { runningO += 1 }
        }
        reportIfDrained()
    }

    private func reportIfDrained() {
        if tasks.isEmpty && !order.contains(where: { states[$0].map { !$0.isTerminal && !isWaiting($0) } ?? false }) {
            continuation.yield(.drained)
        }
    }

    private func launch(_ r: JobRequest) {
        let control = JobControl()
        control.prefersPowerEfficiency = powerEfficient || throttled
        controls[r.id] = control
        setState(r.id, .analyzing)
        let id = r.id
        let work = self.work
        tasks[id] = Task.detached(priority: .userInitiated) { [weak self] in
            let progress: @Sendable (JobProgress) -> Void = { [weak self] p in
                Task { await self?.progress(id, p) }
            }
            do {
                let result = try await work(r, control, progress)
                await self?.finished(id, .done(result))
            } catch let e as TranscodeError where e == .cancelled {
                await self?.finished(id, .cancelled)
            } catch let e as TranscodeError {
                if case .outputNotWritable(let folder) = e {
                    await self?.finished(id, .waitingForFolderAccess(folder))
                } else {
                    await self?.finished(id, .failed(TranscodeFailure(e)))
                }
            } catch {
                await self?.finished(id, control.isCancelled ? .cancelled : .failed(TranscodeFailure(error)))
            }
        }
    }

    private func progress(_ id: JobID, _ p: JobProgress) {
        guard tasks[id] != nil, let s = states[id] else { return }
        lastProgress[id] = p
        switch s {
        case .paused: setState(id, .paused(p))
        case .cancelled, .done, .failed: break
        default: setState(id, p.phase == .finalizing ? .finalizing : .running(p))
        }
    }

    private func finished(_ id: JobID, _ state: JobState) {
        tasks[id] = nil
        controls[id] = nil
        lastProgress[id] = nil
        if requests[id] != nil { setState(id, state) }
        persist()
        pump()
        if !isStarted { reportIfDrained() }
    }

    private func setState(_ id: JobID, _ s: JobState) {
        states[id] = s
        continuation.yield(.state(id, s))
    }

    // MARK: Persistence

    private func persist() {
        guard let url = persistenceURL else { return }
        let snap = snapshot()
        let data = try? JSONEncoder().encode(snap)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data?.write(to: url, options: .atomic)
    }

    /// Restores a persisted queue. In-flight jobs go back to queued (their partial files are cleaned).
    public func restore() -> [JobRequest] {
        guard let url = persistenceURL, let data = try? Data(contentsOf: url),
              let snap = try? JSONDecoder().decode(Snapshot.self, from: data) else { return [] }
        for r in snap.requests where requests[r.id] == nil {
            requests[r.id] = r
            order.append(r.id)
            var s = snap.states[r.id] ?? .queued
            switch s {
            case .done, .failed, .cancelled: break
            default:
                s = .queued
                AtomicOutput.cleanStalePartials(in: r.destination.folder)
            }
            states[r.id] = s
            continuation.yield(.added(r))
            continuation.yield(.state(r.id, s))
        }
        return order.compactMap { requests[$0] }
    }
}
