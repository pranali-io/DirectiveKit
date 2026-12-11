import Foundation

/// The one place DirectiveKit reads a process environment variable.
///
/// A release build reads none: an environment variable must never change what a shipped build does.
enum DirectiveDebugEnvironment {
    /// Console echo of telemetry records (`PRANALI_TELEMETRY_DEBUG=1`). Debug builds only.
    static func telemetryEcho() -> Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["PRANALI_TELEMETRY_DEBUG"] == "1"
        #else
        return false
        #endif
    }
}
