import Foundation
import os

/// Render-pipeline diagnostics. Errors always log (unified log + stderr); the
/// stage-by-stage tracing used to find dead render stages stays available
/// behind CONSTELLATE_RENDER_LOG=1 so a broken pipeline is never silent again.
enum RenderLog {
    static let logger = Logger(subsystem: "local.constellate.macos", category: "render")
    static let verbose = ProcessInfo.processInfo.environment["CONSTELLATE_RENDER_LOG"] == "1"

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        FileHandle.standardError.write(Data("[constellate ERROR] \(message)\n".utf8))
    }

    static func trace(_ message: @autoclosure () -> String) {
        guard verbose else { return }
        let m = message()
        logger.debug("\(m, privacy: .public)")
        FileHandle.standardError.write(Data("[constellate] \(m)\n".utf8))
    }

    /// Probe markers always print — the probe only runs when explicitly asked.
    static func probe(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        FileHandle.standardError.write(Data("[constellate PROBE] \(message)\n".utf8))
    }
}
