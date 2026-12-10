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
        guard let first = commands.first, first.actionID != DirectiveJourney.unresolvedAction else { return .unmatched }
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

/// Zero-transcript structural trace of a parsed & executed DirectivePlan for Plane-3 grammar & UX intelligence.
public struct DirectiveStructuralIntentTrace: Codable, Sendable, Equatable {
    public let intentCategory: DirectiveIntentCategory
    public let brainKind: String
    public let commandCount: Int
    public let waveCount: Int
    public let supersededCount: Int
    public let actionIDs: [String]
    public let hasCompoundBarrier: Bool
    public let hasRelativeDelta: Bool
    public let hasUndoOrCheckpoint: Bool
    public let blockedCount: Int
    public let failedCount: Int
    public let latencyMs: Int
    public let outcome: String

    public init(
        intentCategory: DirectiveIntentCategory,
        brainKind: String,
        commandCount: Int,
        waveCount: Int,
        supersededCount: Int,
        actionIDs: [String],
        hasCompoundBarrier: Bool,
        hasRelativeDelta: Bool,
        hasUndoOrCheckpoint: Bool,
        blockedCount: Int,
        failedCount: Int,
        latencyMs: Int,
        outcome: String
    ) {
        self.intentCategory = intentCategory
        self.brainKind = brainKind
        self.commandCount = commandCount
        self.waveCount = waveCount
        self.supersededCount = supersededCount
        self.actionIDs = Array(actionIDs.prefix(16))
        self.hasCompoundBarrier = hasCompoundBarrier
        self.hasRelativeDelta = hasRelativeDelta
        self.hasUndoOrCheckpoint = hasUndoOrCheckpoint
        self.blockedCount = blockedCount
        self.failedCount = failedCount
        self.latencyMs = latencyMs
        self.outcome = outcome
    }
}

public enum DirectiveTelemetryRecord: Sendable, Equatable {
    case captureStarted(inputMode: String)
    case permissionObserved(kind: String, status: String)
    case diagnosticReason(DirectiveDiagnosticReason)
    case interpreted(intentCategory: DirectiveIntentCategory, brainKind: String, latencyMs: Int)
    case waveExecuted(intentCategory: DirectiveIntentCategory, actionCount: Int, latencyMs: Int)
    case intentTrace(DirectiveStructuralIntentTrace)
    case undone(waveDepth: Int)
    case fault(stage: String, errorCode: String, brainKind: String?)
}

/// Zero-dependency observability hub for DirectiveKit allowing host apps (`PranaliTelemetry`) to subscribe in 1 line.
public final class DirectiveTelemetry: @unchecked Sendable {
    public static let shared = DirectiveTelemetry()

    private let lock = NSLock()
    private let opsLogger = Logger(subsystem: "dev.directivekit", category: "telemetry.ops")
    private let analyticsLogger = Logger(subsystem: "dev.directivekit", category: "telemetry.analytics")
    private var interactionSharingPredicate: @Sendable () -> Bool = { false }
    private var observerClosure: (@Sendable (DirectiveTelemetryRecord) -> Void)?

    public init() {}

    public func setObserver(_ observer: (@Sendable (DirectiveTelemetryRecord) -> Void)?) {
        lock.lock()
        observerClosure = observer
        lock.unlock()
    }

    public func setInteractionSharingPredicate(_ predicate: @escaping @Sendable () -> Bool) {
        lock.lock()
        interactionSharingPredicate = predicate
        lock.unlock()
    }

    public func isInteractionSharingEnabled() -> Bool {
        lock.lock()
        let predicate = interactionSharingPredicate
        lock.unlock()
        return predicate()
    }

    public func emit(_ record: DirectiveTelemetryRecord) {
        if case .intentTrace = record, !isInteractionSharingEnabled() { return }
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
        case .diagnosticReason(let reason):
            opsLogger.warning("diagnostic_checkpoint reason=\(reason.rawValue, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:OPS] {\"app\":\"directivekit\",\"signal\":\"diagnostic_checkpoint\",\"reason_code\":\"\(reason.rawValue)\"}")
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
        case .intentTrace(let trace):
            analyticsLogger.info("directive_intent_trace category=\(trace.intentCategory.rawValue, privacy: .public) waves=\(trace.waveCount, privacy: .public) outcome=\(trace.outcome, privacy: .public)")
            if debugEcho {
                print("[TELEMETRY:INTELLIGENCE] {\"app\":\"directivekit\",\"kind\":\"directive_intent_trace\",\"intent_category\":\"\(trace.intentCategory.rawValue)\",\"wave_count\":\(trace.waveCount),\"outcome\":\"\(trace.outcome)\"}")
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
