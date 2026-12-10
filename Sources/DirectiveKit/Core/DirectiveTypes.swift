import Foundation

// MARK: - Layer 1: Canonical Capability Graph Types

/// Strongly typed value carried across actions, parameters, and undo history.
public enum DirectiveValue: Codable, Hashable, Sendable, CustomStringConvertible {
    case none
    case bool(Bool)
    case number(Double)
    case text(String)
    /// Relative adjustment expressed in canonical steps (e.g., +1 = +1/3 stop, -2 = -2/3 stop).
    case delta(Int)

    public var asDouble: Double? {
        switch self {
        case .number(let n): return n
        case .text(let s): return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    public var asInt: Int? {
        guard let d = asDouble, d.isFinite else { return nil }
        let rounded = d.rounded()
        guard rounded >= Double(Int.min / 2), rounded <= Double(Int.max / 2) else { return nil }
        return Int(exactly: rounded)
    }

    public var asString: String? {
        switch self {
        case .text(let s): return s
        case .number: return description
        case .bool(let b): return b ? "on" : "off"
        default: return nil
        }
    }

    public var asBool: Bool? {
        switch self {
        case .bool(let b): return b
        case .text(let s):
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "on", "yes", "1", "enable", "enabled": return true
            case "false", "off", "no", "0", "disable", "disabled": return false
            default: return nil
            }
        default: return nil
        }
    }

    public var asDelta: Int? {
        if case .delta(let d) = self { return d }
        return nil
    }

    public var description: String {
        switch self {
        case .none: return "trigger"
        case .bool(let v): return v ? "on" : "off"
        case .number(let n):
            if n.isFinite && n.truncatingRemainder(dividingBy: 1) == 0 && abs(n) < Double(Int.max / 2), let i = Int(exactly: n) {
                return "\(i)"
            }
            return String(format: "%.2g", n)
        case .text(let s): return s
        case .delta(let d): return d >= 0 ? "+\(d)" : "\(d)"
        }
    }
}

/// Describes what values a canonical action accepts.
public enum DirectiveParameterKind: Equatable, Sendable {
    case trigger
    case toggle
    case discrete(choices: [String], unit: String? = nil)
    case numeric(range: ClosedRange<Double>, step: Double = 1, unit: String? = nil)
    case text(placeholder: String? = nil)
}

/// Controls how aggressively an action may execute from live speech.
public enum DirectiveSafetyTier: String, Codable, Sendable, Equatable {
    /// Safe to execute immediately in real time (e.g., exposure, dimmer, search, status readback).
    case immediate
    /// Requires explicit confirmation before execution (e.g., destructive reset).
    case confirm
    /// Disabled for voice unless an explicit opt-in guard flag is enabled (e.g., stop recording, unlock door).
    case guarded
}

/// Controls concurrency scheduling in DirectivePipeline.
public enum DirectiveExecutionPolicy: Hashable, Sendable {
    /// Independent of other actions; may execute concurrently inside a parallel wave.
    case parallel
    /// Must execute strictly one-at-a-time on the named hardware/resource lane (e.g., "usb-cam-a1").
    case serial(lane: String)
    /// Runs alone after prior waves finish and before subsequent waves begin.
    case exclusive
}

/// Whether a successful action reveals a result the user needs time to see.
public enum DirectiveActionPresentation: Sendable, Equatable {
    case display
    case change
}

/// Context passed into an action handler when executed by DirectivePipeline.
public struct DirectiveInvocation: Sendable {
    public let actionID: String
    public let scope: String?
    public let value: DirectiveValue
    public let utterance: String
    public init(actionID: String, scope: String?, value: DirectiveValue, utterance: String) {
        self.actionID = actionID
        self.scope = scope
        self.value = value
        self.utterance = utterance
    }
}

/// Outcome returned by an action handler. Returning previousValue enables automatic undo ("go back").
public struct DirectiveActionOutcome: Sendable, Equatable {
    public let succeeded: Bool
    /// Short, eyes-up whisper confirmation (e.g. "α1, 2000" or "Kitchen 40%").
    public let spokenSummary: String
    public let previousValue: DirectiveValue?
    public let appliedValue: DirectiveValue?
    public let clamped: Bool

    public init(
        succeeded: Bool = true,
        spokenSummary: String,
        previousValue: DirectiveValue? = nil,
        appliedValue: DirectiveValue? = nil,
        clamped: Bool = false
    ) {
        self.succeeded = succeeded
        self.spokenSummary = spokenSummary
        self.previousValue = previousValue
        self.appliedValue = appliedValue
        self.clamped = clamped
    }
}

/// A single registered canonical capability (Layer 1).
public struct DirectiveActionDescriptor: Identifiable, Sendable {
    public let id: String
    /// Optional target scope (e.g., "fx30", "a1", "living_room"). Nil means global/focused target.
    public let scope: String?
    public let title: String
    public let summary: String
    public let synonyms: [String]
    public let parameter: DirectiveParameterKind
    public let safety: DirectiveSafetyTier
    public let execution: DirectiveExecutionPolicy
    public let isReadOnlyCheck: Bool
    public let guardKey: String?
    public let presentation: DirectiveActionPresentation

    public var qualifiedKey: String {
        if let scope, !scope.isEmpty { return "\(scope)::\(id)" }
        return id
    }

    public init(
        id: String,
        scope: String? = nil,
        title: String? = nil,
        summary: String = "",
        synonyms: [String] = [],
        parameter: DirectiveParameterKind = .trigger,
        safety: DirectiveSafetyTier = .immediate,
        execution: DirectiveExecutionPolicy = .parallel,
        isReadOnlyCheck: Bool = false,
        guardKey: String? = nil,
        presentation: DirectiveActionPresentation = .change
    ) {
        self.id = id
        self.scope = scope
        self.title = title ?? Self.inferredTitle(from: id)
        self.summary = summary
        self.synonyms = synonyms
        self.parameter = parameter
        self.safety = safety
        self.execution = execution
        self.isReadOnlyCheck = isReadOnlyCheck
        self.guardKey = guardKey
        self.presentation = presentation
    }

    private static func inferredTitle(from id: String) -> String {
        let last = id.split(separator: ".").last.map(String.init) ?? id
        return last
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .capitalized
    }
}

// MARK: - Planning & Pipeline Types

/// A resolved step emitted by Layer 2 heuristics or a Layer 3 DirectiveBrain.
public struct DirectiveCommand: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let actionID: String
    public let scope: String?
    public let value: DirectiveValue
    public let sourceClause: String?
    /// If true, forces a wave barrier before this command runs ("... then check battery").
    public let waitForPrevious: Bool
    /// If true, reverts the previous value recorded in DirectiveMemory for (actionID, scope).
    public let isUndo: Bool
    /// Optional named checkpoint to restore (e.g., "back to one").
    public let checkpointName: String?

    public var targetKey: String {
        if let scope, !scope.isEmpty { return "\(scope)::\(actionID)" }
        return actionID
    }

    public init(
        id: UUID = UUID(),
        actionID: String,
        scope: String? = nil,
        value: DirectiveValue = .none,
        waitForPrevious: Bool = false,
        isUndo: Bool = false,
        checkpointName: String? = nil,
        sourceClause: String? = nil
    ) {
        self.id = id
        self.actionID = actionID
        self.scope = scope
        self.value = value
        self.sourceClause = sourceClause
        self.waitForPrevious = waitForPrevious
        self.isUndo = isUndo
        self.checkpointName = checkpointName
    }
}

/// Structured plan produced from an utterance or partial transcript.
public struct DirectivePlan: Equatable, Sendable {
    public let utterance: String
    public let commands: [DirectiveCommand]
    public let brainSource: String
    public let explanation: String?

    public init(utterance: String, commands: [DirectiveCommand], brainSource: String, explanation: String? = nil) {
        self.utterance = utterance
        self.commands = commands
        self.brainSource = brainSource
        self.explanation = explanation
    }
}

/// Final execution report for a single command in a pipeline run.
public struct DirectiveExecutionResult: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable, Equatable {
        case executed
        case clamped
        case superseded
        case blockedBySafety
        case confirmationRequired
        case notFound
        case failed
    }

    public let id: UUID
    public let command: DirectiveCommand
    public let status: Status
    public let spokenSummary: String
    public let waveIndex: Int

    public init(id: UUID = UUID(), command: DirectiveCommand, status: Status, spokenSummary: String, waveIndex: Int) {
        self.id = id
        self.command = command
        self.status = status
        self.spokenSummary = spokenSummary
        self.waveIndex = waveIndex
    }
}

/// Listening mode tailored for noisy live stages vs. car dictation.
public enum DirectiveListeningMode: String, CaseIterable, Identifiable, Sendable {
    case pushToTalk = "Push to Cue"
    case wakeWord = "Wake Word"
    case briefDictation = "Brief Dictation"
    public var id: Self { self }
}
