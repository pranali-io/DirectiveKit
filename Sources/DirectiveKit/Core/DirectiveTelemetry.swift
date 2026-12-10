import Foundation
import OSLog

/// Bounded low-cardinality intent category emitted by DirectiveKit without ever logging raw voice transcripts.
public enum DirectiveIntentCategory: String, Codable, Sendable, CaseIterable {
    case navigation
    case filter
    case playback
    case exposure
    case framing
    case forecast
    case undo
    case unmatched
    case lowConfidence = "low_confidence"

    public static func classify(commands: [DirectiveCommand]) -> DirectiveIntentCategory {
        guard let first = commands.first else { return .unmatched }
        if first.isUndo || first.checkpointName != nil { return .undo }
        let id = first.actionID.lowercased()
        if id.contains("iso") || id.contains("shutter") || id.contains("iris") || id.contains("aperture")
            || id.contains("kelvin") || id.contains("wb") || id.contains("nd") || id.contains("exposure") {
            return .exposure
        }
        if id.contains("play") || id.contains("pause") || id.contains("record") || id.contains("scrub") || id.contains("stop") {
            return .playback
        }
        if id.contains("crop") || id.contains("frame") || id.contains("zoom") || id.contains("dancer") {
            return .framing
        }
        if id.contains("forecast") || id.contains("deal") || id.contains("pipeline") || id.contains("quarter") {
            return .forecast
        }
        if id.contains("filter") || id.contains("search") || id.contains("sort") {
            return .filter
        }
        return .navigation
    }
}

public enum DirectiveTelemetryRecord: Sendable, Equatable {
    case captureStarted(inputMode: String)
    case permissionObserved(kind: String, status: String)
    case interpreted(intentCategory: DirectiveIntentCategory, brainKind: String, latencyMs: Int)
    case waveExecuted(intentCategory: DirectiveIntentCategory, actionCount: Int, latencyMs: Int)
    case undone(waveDepth: Int)
    case fault(stage: String, errorCode: String, brainKind: String?)
}

/// Zero-dependency observability hub for DirectiveKit allowing host apps (`PranaliTelemetry`) to subscribe in 1 line.
public final class DirectiveTelemetry: @unchecked Sendable {
    public static let shared = DirectiveTelemetry()

    private let lock = NSLock()
    private let opsLogger = Logger(subsystem: "dev.directivekit", category: "telemetry.ops")
    private let analyticsLogger = Logger(subsystem: "dev.directivekit", category: "telemetry.analytics")
    private var observerClosure: (@Sendable (DirectiveTelemetryRecord) -> Void)?

    public init() {}

    public func setObserver(_ observer: (@Sendable (DirectiveTelemetryRecord) -> Void)?) {
        lock.lock()
        observerClosure = observer
        lock.unlock()
    }

    public func emit(_ record: DirectiveTelemetryRecord) {
        lock.lock()
        let obs = observerClosure
        lock.unlock()

        let debugEcho = ProcessInfo.processInfo.environment["PRANALI_TELEMETRY_DEBUG"] == "1"
        switch record {
        case .captureStarted(let mode):
            analyticsLogger.info("directive_capture_started mode=\(mode, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:ANALYTICS] {\"app\":\"directivekit\",\"event\":\"directive_capture_started\",\"input_mode\":\"\(mode)\"}")
            }
        case .permissionObserved(let kind, let status):
            opsLogger.info("permission_state_observed kind=\(kind, privacy: .public) status=\(status, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:OPS] {\"app\":\"directivekit\",\"signal\":\"permission_state_observed\",\"permission_kind\":\"\(kind)\",\"permission_status\":\"\(status)\"}")
            }
        case .interpreted(let cat, let brain, let ms):
            analyticsLogger.info("directive_interpreted category=\(cat.rawValue, privacy: .public) brain=\(brain, privacy: .public) ms=\(ms, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:ANALYTICS] {\"app\":\"directivekit\",\"event\":\"directive_interpreted\",\"intent_category\":\"\(cat.rawValue)\",\"brain_kind\":\"\(brain)\",\"latency_ms\":\(ms)}")
            }
        case .waveExecuted(let cat, let count, let ms):
            analyticsLogger.info("directive_wave_executed category=\(cat.rawValue, privacy: .public) count=\(count, privacy: .public) ms=\(ms, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:ANALYTICS] {\"app\":\"directivekit\",\"event\":\"directive_wave_executed\",\"intent_category\":\"\(cat.rawValue)\",\"action_count\":\(count),\"latency_ms\":\(ms)}")
            }
        case .undone(let depth):
            analyticsLogger.info("directive_undone depth=\(depth, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:ANALYTICS] {\"app\":\"directivekit\",\"event\":\"directive_undone\",\"wave_depth\":\(depth)}")
            }
        case .fault(let stage, let code, let brain):
            opsLogger.error("directive_engine_fault stage=\(stage, privacy: .public) code=\(code, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:OPS] {\"app\":\"directivekit\",\"signal\":\"directive_engine_fault\",\"operation_stage\":\"\(stage)\",\"error_code\":\"\(code)\",\"brain_kind\":\"\(brain ?? "none")\"}")
            }
        }
        obs?(record)
    }
}
