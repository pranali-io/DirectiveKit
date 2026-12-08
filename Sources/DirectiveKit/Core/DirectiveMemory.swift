import Foundation
import Observation

/// Immutable record of an executed state change used for deterministic undo and contextual memory.
public struct DirectiveHistoryRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let actionID: String
    public let scope: String?
    public let previousValue: DirectiveValue
    public let appliedValue: DirectiveValue
    public let utterance: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        actionID: String,
        scope: String?,
        previousValue: DirectiveValue,
        appliedValue: DirectiveValue,
        utterance: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.actionID = actionID
        self.scope = scope
        self.previousValue = previousValue
        self.appliedValue = appliedValue
        self.utterance = utterance
    }
}

/// Rolling state & undo memory powering "go back to the previous setting", "undo ISO",
/// and named scene checkpoints ("mark one" -> "back to one").
@MainActor @Observable public final class DirectiveMemory {
    public private(set) var history: [DirectiveHistoryRecord] = []
    public private(set) var checkpoints: [String: [String: DirectiveValue]] = [:]
    private let maxHistory: Int

    public init(maxHistory: Int = 64) {
        self.maxHistory = max(8, maxHistory)
    }

    public func record(
        actionID: String,
        scope: String?,
        previousValue: DirectiveValue,
        appliedValue: DirectiveValue,
        utterance: String
    ) {
        guard previousValue != appliedValue else { return }
        let entry = DirectiveHistoryRecord(
            actionID: actionID,
            scope: scope,
            previousValue: previousValue,
            appliedValue: appliedValue,
            utterance: utterance
        )
        history.append(entry)
        if history.count > maxHistory {
            history.removeFirst(history.count - maxHistory)
        }
    }

    /// Returns the most recent reversible change, optionally narrowed by actionID and/or scope.
    public func lastChange(actionID: String? = nil, scope: String? = nil) -> DirectiveHistoryRecord? {
        history.last { record in
            let actionMatch = (actionID == nil || actionID == "*" || record.actionID == actionID)
            let scopeMatch = (scope == nil || record.scope == scope)
            return actionMatch && scopeMatch
        }
    }

    /// Removes a specific history record by ID after undo succeeds so failed restores stay retryable.
    @discardableResult
    public func removeChange(id: UUID) -> DirectiveHistoryRecord? {
        guard let idx = history.firstIndex(where: { $0.id == id }) else { return nil }
        return history.remove(at: idx)
    }

    /// Pops and returns the most recent matching record so repeated "undo" walks back step-by-step.
    public func popLastChange(actionID: String? = nil, scope: String? = nil) -> DirectiveHistoryRecord? {
        guard let match = lastChange(actionID: actionID, scope: scope) else { return nil }
        return removeChange(id: match.id)
    }

    public func saveCheckpoint(named name: String, snapshot: [String: DirectiveValue]) {
        checkpoints[name.lowercased()] = snapshot
    }

    public func checkpoint(named name: String) -> [String: DirectiveValue]? {
        checkpoints[name.lowercased()]
    }

    public func clear() {
        history.removeAll()
    }

    /// Compact summary of recent changes for LLM prompt grounding.
    public func exportRecentContext(limit: Int = 8) -> String {
        let slice = history.suffix(limit)
        guard !slice.isEmpty else { return "Recent changes: none" }
        return "Recent changes:\n" + slice.map { r in
            let sc = r.scope.map { "[\($0)] " } ?? ""
            return "- \(sc)\(r.actionID): \(r.previousValue) -> \(r.appliedValue)"
        }.joined(separator: "\n")
    }
}
