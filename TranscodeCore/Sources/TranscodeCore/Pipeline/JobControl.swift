import Foundation

/// Thread-safe cooperative pause / cancel shared between the scheduler and a running pipeline.
public final class JobControl: @unchecked Sendable {
    private let cond = NSCondition()
    private var paused = false
    private var cancelled = false
    private var powerEfficient = false
    private var cancelHandlers: [@Sendable () -> Void] = []

    public init() {}

    public var isCancelled: Bool {
        cond.lock(); defer { cond.unlock() }
        return cancelled
    }

    public var isPaused: Bool {
        cond.lock(); defer { cond.unlock() }
        return paused
    }

    /// When true, new encoder sessions favour efficiency (thermal / Low Power Mode).
    public var prefersPowerEfficiency: Bool {
        get { cond.lock(); defer { cond.unlock() }; return powerEfficient }
        set { cond.lock(); powerEfficient = newValue; cond.unlock() }
    }

    public func pause() {
        cond.lock(); paused = true; cond.unlock()
    }

    public func resume() {
        cond.lock(); paused = false; cond.broadcast(); cond.unlock()
    }

    public func cancel() {
        cond.lock()
        cancelled = true
        paused = false
        let handlers = cancelHandlers
        cancelHandlers = []
        cond.broadcast()
        cond.unlock()
        handlers.forEach { $0() }
    }

    /// Calls `handler` once when the job is cancelled (right away if it already is).
    func onCancel(_ handler: @escaping @Sendable () -> Void) {
        cond.lock()
        let now = cancelled
        if !now { cancelHandlers.append(handler) }
        cond.unlock()
        if now { handler() }
    }

    /// Runs async work that stops when the job is cancelled.
    func cancelling<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try checkpoint()
        let task = Task { try await work() }
        onCancel { task.cancel() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Blocks the calling (pipeline) thread while paused. Throws if cancelled.
    public func checkpoint() throws {
        cond.lock()
        while paused && !cancelled { cond.wait() }
        let c = cancelled
        cond.unlock()
        if c { throw TranscodeError.cancelled }
    }
}

/// Emits progress at most `hz` times per second.
final class ProgressThrottle: @unchecked Sendable {
    private let interval: TimeInterval
    private var last: TimeInterval = 0
    private let lock = NSLock()
    private let sink: @Sendable (JobProgress) -> Void

    init(hz: Double = 10, sink: @escaping @Sendable (JobProgress) -> Void) {
        interval = 1 / hz
        self.sink = sink
    }

    func report(force: Bool = false, _ make: () -> JobProgress) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard force || now - last >= interval else { lock.unlock(); return }
        last = now
        lock.unlock()
        sink(make())
    }
}

/// Tracks throughput for progress reporting.
struct ThroughputMeter {
    let started = ProcessInfo.processInfo.systemUptime
    var frames = 0

    var elapsed: Double { ProcessInfo.processInfo.systemUptime - started }

    func progress(mediaDone: Double, mediaTotal: Double, bytes: Int64, pass: Int, passCount: Int,
                  passOffset: Double = 0, passWeight: Double = 1) -> JobProgress {
        let frac = mediaTotal > 0 ? min(1, max(0, mediaDone / mediaTotal)) : 0
        let e = max(elapsed, 0.001)
        let speed = mediaDone / e
        let eta: Double? = frac > 0.02 ? e * (1 - frac) / frac : nil
        return JobProgress(fraction: passOffset + frac * passWeight, framesPerSecond: Double(frames) / e, speed: speed,
                           etaSeconds: eta, bytesWritten: bytes, pass: pass, passCount: passCount, phase: .encoding)
    }
}

func fileSize(_ url: URL) -> Int64 {
    var st = stat()
    return stat(url.path, &st) == 0 ? Int64(st.st_size) : 0
}
