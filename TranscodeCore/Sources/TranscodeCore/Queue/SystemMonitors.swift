import Foundation

/// Thermal and power state, as an async stream (no polling).
public struct SystemConditions: Sendable, Hashable {
    public var thermal: ProcessInfo.ThermalState
    public var lowPowerMode: Bool

    /// Serious/critical heat or Low Power Mode: run one job at a time and favour efficiency.
    public var shouldThrottle: Bool { thermal == .serious || thermal == .critical }
    public var prefersEfficiency: Bool { shouldThrottle || lowPowerMode }

    public static var current: SystemConditions {
        SystemConditions(thermal: ProcessInfo.processInfo.thermalState, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
}

public enum SystemMonitor {
    public static func conditions() -> AsyncStream<SystemConditions> {
        AsyncStream { continuation in
            continuation.yield(.current)
            let center = NotificationCenter.default
            let names: [Notification.Name] = [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange]
            let tokens = names.map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield(.current) }
            }
            let box = ObserverBox(tokens)
            continuation.onTermination = { _ in box.remove() }
        }
    }

    private final class ObserverBox: @unchecked Sendable {
        let tokens: [NSObjectProtocol]
        init(_ t: [NSObjectProtocol]) { tokens = t }
        func remove() { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
    }
}
