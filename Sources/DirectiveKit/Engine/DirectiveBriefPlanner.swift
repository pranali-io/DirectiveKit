import Foundation
import Observation

/// A single actionable or read-only verification item parsed from a pre-shoot dictation brief.
public struct DirectiveBriefItem: Identifiable, Equatable, Sendable {
    public enum Kind: String, Sendable, Equatable {
        case check
        case action
    }

    public enum State: String, Sendable, Equatable {
        case pending
        case completed
        case failed
        case skipped
    }

    public let id: UUID
    public let rawClause: String
    public let kind: Kind
    public let command: DirectiveCommand?
    public var autoRunOnConnect: Bool
    public var state: State
    public var resultSummary: String?

    public init(
        id: UUID = UUID(),
        rawClause: String,
        kind: Kind,
        command: DirectiveCommand?,
        autoRunOnConnect: Bool = true,
        state: State = .pending,
        resultSummary: String? = nil
    ) {
        self.id = id
        self.rawClause = rawClause
        self.kind = kind
        self.command = command
        self.autoRunOnConnect = autoRunOnConnect
        self.state = state
        self.resultSummary = resultSummary
    }
}

/// A structured pre-shoot or commute dictation brief containing ordered checks and setting changes.
public struct DirectiveBrief: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let transcript: String
    public var items: [DirectiveBriefItem]

    public var checks: [DirectiveBriefItem] { items.filter { $0.kind == .check } }
    public var actions: [DirectiveBriefItem] { items.filter { $0.kind == .action } }

    public init(id: UUID = UUID(), createdAt: Date = Date(), transcript: String, items: [DirectiveBriefItem]) {
        self.id = id
        self.createdAt = createdAt
        self.transcript = transcript
        self.items = items
    }
}

/// Converts multi-sentence spoken briefs (e.g., dictated in the car before a gig)
/// into an inspectable, runnable checklist of checks and hardware actions.
@MainActor @Observable public final class DirectiveBriefPlanner {
    public private(set) var activeBrief: DirectiveBrief?
    private let registry: DirectiveRegistry
    private let pipeline: DirectivePipeline

    public init(registry: DirectiveRegistry, pipeline: DirectivePipeline) {
        self.registry = registry
        self.pipeline = pipeline
    }

    public func buildBrief(from transcript: String, using brain: any DirectiveBrain) async throws -> DirectiveBrief {
        let clauses = splitBriefClauses(transcript)
        var items: [DirectiveBriefItem] = []
        for clause in clauses {
            let plan = try await brain.interpret(utterance: clause, registry: registry, memory: pipeline.memory)
            if plan.commands.isEmpty {
                let looksLikeCheck = Self.isCheckPhrase(clause)
                items.append(DirectiveBriefItem(
                    rawClause: clause,
                    kind: looksLikeCheck ? .check : .action,
                    command: nil,
                    autoRunOnConnect: false
                ))
            } else {
                for cmd in plan.commands {
                    let entry = registry.resolve(actionID: cmd.actionID, scope: cmd.scope)
                    let isCheck = entry?.descriptor.isReadOnlyCheck == true || Self.isCheckPhrase(clause)
                    let safeAuto = entry?.descriptor.safety == .immediate
                    items.append(DirectiveBriefItem(
                        rawClause: clause,
                        kind: isCheck ? .check : .action,
                        command: cmd,
                        autoRunOnConnect: safeAuto
                    ))
                }
            }
        }
        let brief = DirectiveBrief(transcript: transcript, items: items)
        activeBrief = brief
        return brief
    }

    /// Executes all pending auto-runnable items in the active brief (checks first, then actions).
    public func runActiveBrief(onlyAutoRun: Bool = false) async {
        guard var brief = activeBrief else { return }
        // Run read-only checks first, then mutations
        let orderedIndices = brief.items.indices.sorted { lhs, rhs in
            if brief.items[lhs].kind != brief.items[rhs].kind {
                return brief.items[lhs].kind == .check
            }
            return lhs < rhs
        }
        for idx in orderedIndices {
            let item = brief.items[idx]
            guard item.state == .pending, let cmd = item.command else { continue }
            if onlyAutoRun && !item.autoRunOnConnect { continue }
            let plan = DirectivePlan(utterance: item.rawClause, commands: [cmd], brainSource: "brief")
            let results = await pipeline.execute(plan)
            if let first = results.first {
                brief.items[idx].state = (first.status == .executed || first.status == .clamped) ? .completed : .failed
                brief.items[idx].resultSummary = first.spokenSummary
            }
        }
        activeBrief = brief
    }

    public func clearBrief() {
        activeBrief = nil
    }

    private func splitBriefClauses(_ text: String) -> [String] {
        let normalized = text
            .replacingOccurrences(of: "\n", with: ". ")
            .replacingOccurrences(of: ";", with: ". ")
        // Split on sentence-ending punctuation ONLY when followed by whitespace or end-of-string,
        // preserving decimal values like "f/2.8" or "29.97".
        let pattern = "[.!?]+(?=\\s|$)"
        var out: [String] = []
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let ns = normalized as NSString
            let matches = regex.matches(in: normalized, range: NSRange(location: 0, length: ns.length))
            var cursor = 0
            for m in matches {
                let delimiter = ns.substring(with: m.range)
                let rawPiece = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let piece = delimiter.contains("?") ? "\(rawPiece)?" : rawPiece
                if !piece.isEmpty { out.append(piece) }
                cursor = m.range.location + m.range.length
            }
            if cursor < ns.length {
                let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { out.append(tail) }
            }
        } else {
            let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out.append(trimmed) }
        }
        return out
    }

    private static func isCheckPhrase(_ clause: String) -> Bool {
        let lower = clause.lowercased()
        return lower.hasPrefix("check ") || lower.contains("verify ") || lower.contains("make sure ") ||
               lower.contains("confirm ") || lower.contains("gate check") || lower.contains("battery") ||
               lower.contains("radio check")
    }
}
