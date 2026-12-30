import Foundation
import OSLog

/// Immutable so the same recording can be timed on the main and audio threads.
struct RecordingStartupTrace: Sendable {
    private static let logger = Logger(subsystem: "com.banyudu.parrot", category: "Startup")
    private let id = String(UUID().uuidString.prefix(8))
    private let startedAt: TimeInterval

    init(eventTimestamp: TimeInterval? = nil) {
        startedAt = eventTimestamp ?? ProcessInfo.processInfo.systemUptime
    }

    func mark(_ stage: String, at timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let milliseconds = String(format: "%.1f", (timestamp - startedAt) * 1000)
        Self.logger.notice("[Startup] \(id, privacy: .public) +\(milliseconds, privacy: .public) ms: \(stage, privacy: .public)")
    }
}
