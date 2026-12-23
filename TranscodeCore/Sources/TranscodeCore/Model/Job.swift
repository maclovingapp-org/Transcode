import Foundation

public typealias JobID = UUID

public enum TranscodeError: Error, Sendable, Hashable, LocalizedError {
    case unsupported(UnsupportedReason)
    case hardwareEncoderUnavailable(codec: String)
    case encoderRefusedConfiguration(codec: String, detail: String)
    case readerFailed(String)
    case writerFailed(String)
    case outputNotWritable(folder: URL)
    case cancelled
    case invalidSettings(String)
    case imageFailed(String)
    case targetTooSmall(String)
    case sourceMissing(URL)

    public var errorDescription: String? {
        switch self {
        case .unsupported(let r): r.message
        case .hardwareEncoderUnavailable(let codec):
            "This Mac doesn't have a hardware \(codec) encoder. Turn on “Allow software encoding” in Settings, or pick another preset."
        case .encoderRefusedConfiguration(let codec, let detail):
            "The \(codec) hardware encoder refused these settings (\(detail)). Try again with the software encoder, or choose a smaller size."
        case .readerFailed(let d):
            "Transcode couldn't keep reading the source (\(d)). The file may be damaged."
        case .writerFailed(let d):
            "Transcode couldn't write the output (\(d)). Check that the destination has free space."
        case .outputNotWritable(let folder):
            "Transcode needs your OK to save in “\(folder.lastPathComponent)”. Choose Allow in the next panel, or pick another output folder in Settings."
        case .cancelled:
            "Cancelled."
        case .invalidSettings(let d):
            "These settings can't be used together: \(d)."
        case .imageFailed(let d):
            "The image couldn't be converted (\(d))."
        case .targetTooSmall(let d):
            d
        case .sourceMissing(let url):
            "“\(url.lastPathComponent)” has moved or been deleted."
        }
    }

    /// Whether offering "Retry with software encoder" makes sense.
    public var suggestsSoftwareRetry: Bool {
        switch self {
        case .hardwareEncoderUnavailable, .encoderRefusedConfiguration: true
        default: false
        }
    }
}

public struct JobProgress: Sendable, Hashable, Codable {
    /// 0…1 over the whole job (including corrective passes).
    public var fraction: Double
    public var framesPerSecond: Double
    /// Multiple of realtime.
    public var speed: Double
    public var etaSeconds: Double?
    public var bytesWritten: Int64
    public var pass: Int
    public var passCount: Int
    public var phase: Phase

    public enum Phase: String, Sendable, Codable, Hashable {
        case analyzing, preparing, encoding, finalizing, verifying
    }

    public init(fraction: Double = 0, framesPerSecond: Double = 0, speed: Double = 0, etaSeconds: Double? = nil,
                bytesWritten: Int64 = 0, pass: Int = 1, passCount: Int = 1, phase: Phase = .encoding) {
        self.fraction = fraction
        self.framesPerSecond = framesPerSecond
        self.speed = speed
        self.etaSeconds = etaSeconds
        self.bytesWritten = bytesWritten
        self.pass = pass
        self.passCount = passCount
        self.phase = phase
    }
}

public struct JobResult: Sendable, Hashable, Codable {
    public var outputURL: URL
    public var outputBytes: Int64
    public var elapsed: Double
    public var mediaDuration: Double
    public var encoderID: String?
    public var usedHardwareEncoder: Bool?
    public var averageFPS: Double
    public var passes: Int
    public var targetBytes: Int64?
    public var summary: String
    public var logURL: URL?

    public var speedMultiple: Double { elapsed > 0 ? mediaDuration / elapsed : 0 }
}

extension JobResult {
    /// For the app's design renders, which show a finished file without converting one.
    public init(outputURL: URL, outputBytes: Int64, mediaDuration: Double, summary: String) {
        self.init(outputURL: outputURL, outputBytes: outputBytes, elapsed: 1, mediaDuration: mediaDuration, encoderID: nil,
                  usedHardwareEncoder: true, averageFPS: 0, passes: 1, targetBytes: nil, summary: summary, logURL: nil)
    }
}

public enum JobState: Sendable, Hashable, Codable {
    case queued
    case analyzing
    case waitingForFolderAccess(URL)
    case running(JobProgress)
    case paused(JobProgress)
    case finalizing
    case done(JobResult)
    case failed(TranscodeFailure)
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .done, .failed, .cancelled: true
        default: false
        }
    }

    public var isActive: Bool {
        switch self {
        case .analyzing, .running, .finalizing: true
        default: false
        }
    }
}

/// Codable, user-facing snapshot of an error.
public struct TranscodeFailure: Sendable, Hashable, Codable, Error {
    public var message: String
    public var suggestsSoftwareRetry: Bool
    public var logURL: URL?

    public init(message: String, suggestsSoftwareRetry: Bool = false, logURL: URL? = nil) {
        self.message = message
        self.suggestsSoftwareRetry = suggestsSoftwareRetry
        self.logURL = logURL
    }

    public init(_ error: Error, logURL: URL? = nil) {
        if let t = error as? TranscodeError {
            self.init(message: t.errorDescription ?? "\(t)", suggestsSoftwareRetry: t.suggestsSoftwareRetry, logURL: logURL)
        } else {
            let ns = error as NSError
            self.init(message: ns.localizedDescription, logURL: logURL)
        }
    }
}
