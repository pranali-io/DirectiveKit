import Foundation

/// Layer 3 pluggable reasoning protocol. Implement this to plug in Apple FoundationModels,
/// OpenAI Realtime, Gemini Live, local MLX, or custom domain parsers.
@MainActor public protocol DirectiveBrain: AnyObject {
    var name: String { get }
    var isAvailable: Bool { get }
    func interpret(utterance: String, registry: DirectiveRegistry, memory: DirectiveMemory) async throws -> DirectivePlan
}

/// Fast (<1 ms), 100% offline deterministic brain covering Layer 1 canonical actions,
/// Layer 2 domain lexicons & user heuristics, chained commands, mid-sentence overrides,
/// relative deltas, and stateful undo ("go back to the previous setting").
@MainActor public final class DeterministicDirectiveBrain: DirectiveBrain {
    public let name = "Deterministic"
    public let isAvailable = true
    public let heuristics: DirectiveHeuristicLayer

    public init(heuristics: DirectiveHeuristicLayer) {
        self.heuristics = heuristics
    }

    public func interpret(utterance: String, registry: DirectiveRegistry, memory: DirectiveMemory) async throws -> DirectivePlan {
        plan(utterance: utterance, registry: registry, memory: memory, preservingGaps: false)
    }

    func plan(
        utterance: String, registry: DirectiveRegistry, memory: DirectiveMemory, preservingGaps: Bool
    ) -> DirectivePlan {
        let expanded = heuristics.expandAliases(in: utterance)
        let trimmedExpanded = expanded.trimmingCharacters(in: .whitespacesAndNewlines)
        if DirectiveKnowledgeCatalog.isQuestionUtterance(trimmedExpanded),
           trimmedExpanded.range(of: #"(?i)\bthen\b"#, options: .regularExpression) == nil,
           trimmedExpanded.range(of: #"(?i)\band\s+(?:explain|describe|define|what|why|how)\b"#, options: .regularExpression) == nil {
            return DirectivePlan(utterance: utterance, commands: [
                DirectiveCommand(
                    actionID: DirectiveKnowledgeCatalog.explainActionID,
                    scope: nil,
                    value: .text(trimmedExpanded),
                    waitForPrevious: false,
                    sourceClause: preservingGaps ? trimmedExpanded : nil
                )
            ], brainSource: name)
        }
        let clauses = splitClausesWithSequencing(expanded)
        var commands: [DirectiveCommand] = []
        var activeScope: String? = nil

        for segment in clauses {
            if segment.waitForPrevious { activeScope = nil }
            let trimmedSegment = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if DirectiveKnowledgeCatalog.isQuestionUtterance(trimmedSegment) {
                commands.append(DirectiveCommand(
                    actionID: DirectiveKnowledgeCatalog.explainActionID,
                    scope: nil,
                    value: .text(trimmedSegment),
                    waitForPrevious: segment.waitForPrevious,
                    sourceClause: preservingGaps ? trimmedSegment : nil
                ))
                continue
            }

            let cleaned = stripFillerPrefix(segment.text)
            guard !cleaned.isEmpty else { continue }

            // Detect mid-sentence override markers ("no wait", "actually", "make that", "instead")
            let isCorrection = segment.isOverride

            // Extract optional target scope ("on A1", "FX30", "all cameras", "living room")
            let (scopeFound, remainder) = extractScope(from: cleaned, registry: registry)
            if let scopeFound { activeScope = scopeFound }

            let negated = preservingGaps && cleaned.range(
                of: #"(?i)\b(?:do not|don['’]?t|never)\b"#, options: .regularExpression
            ) != nil
            let resolved = negated ? [] : parseSingleClause(
                remainder.isEmpty ? cleaned : remainder,
                scope: scopeFound ?? activeScope,
                waitForPrevious: segment.waitForPrevious,
                registry: registry,
                memory: memory
            )

            let parsed = preservingGaps ? resolved.map {
                DirectiveCommand(actionID: $0.actionID, scope: $0.scope, value: $0.value,
                                 waitForPrevious: $0.waitForPrevious, isUndo: $0.isUndo,
                                 checkpointName: $0.checkpointName, sourceClause: cleaned)
            } : resolved

            if isCorrection && !parsed.isEmpty {
                // Mid-sentence override: supersede only within the current sequential segment (never across an explicit "then").
                let segmentStart = segment.waitForPrevious ? commands.endIndex : (commands.lastIndex(where: \.waitForPrevious) ?? 0)
                for cmd in parsed {
                    if let idx = commands[segmentStart...].lastIndex(where: { $0.targetKey == cmd.targetKey }) {
                        if preservingGaps {
                            let old = commands[idx]
                            commands[idx] = DirectiveCommand(actionID: cmd.actionID, scope: cmd.scope,
                                value: cmd.value, waitForPrevious: old.waitForPrevious,
                                isUndo: cmd.isUndo, checkpointName: cmd.checkpointName, sourceClause: cmd.sourceClause)
                            continue
                        }
                        commands.remove(at: idx)
                    }
                    commands.append(cmd)
                }
            } else if isCorrection, !negated, !segment.waitForPrevious,
                      let bareNum = extractNumber(from: remainder.isEmpty ? cleaned : remainder),
                      let prev = commands.last, case .number = prev.value {
                // Bare numeric correction like "ISO 1600, actually 2000"
                let replacement = DirectiveCommand(
                    actionID: prev.actionID,
                    scope: scopeFound ?? prev.scope,
                    value: .number(bareNum),
                    waitForPrevious: prev.waitForPrevious,
                    sourceClause: preservingGaps ? cleaned : nil
                )
                commands.removeLast()
                commands.append(replacement)
            } else if parsed.isEmpty && preservingGaps {
                commands.append(DirectiveCommand(actionID: DirectiveJourney.unresolvedAction,
                                                 value: .text(cleaned), waitForPrevious: true))
            } else {
                commands.append(contentsOf: parsed)
            }
        }

        return DirectivePlan(utterance: utterance, commands: commands, brainSource: name)
    }

    // MARK: - Clause Segmentation

    private struct ClauseSegment {
        let text: String
        let waitForPrevious: Bool
        let isOverride: Bool
    }

    private func splitClausesWithSequencing(_ input: String) -> [ClauseSegment] {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        // Normalize punctuation & separators into tagged tokens
        let overrideMarkers = ["no wait", "no, wait", "wait no", "actually", "make that", "scratch that", "i mean", "change that to", "instead"]
        let sequenceMarkers = ["and then", "then", "after that", "followed by"]
        let parallelMarkers = [" and ", ", ", "; ", " also "]

        for m in overrideMarkers {
            text = replaceCaseInsensitive(text, target: m, with: " ||OVERRIDE|| ")
        }
        for m in sequenceMarkers {
            let marker = NSRegularExpression.escapedPattern(for: m)
            text = text.replacingOccurrences(of: "(?i)\\b" + marker + "\\b", with: " ||SEQ|| ", options: .regularExpression)
        }
        for m in parallelMarkers {
            text = replaceCaseInsensitive(text, target: m, with: " ||PAR|| ")
        }

        var segments: [ClauseSegment] = []
        var pendingSeq = false
        var pendingOverride = false
        let tokens = text.components(separatedBy: "||")
        for token in tokens {
            let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if t == "SEQ" { pendingSeq = true; continue }
            if t == "OVERRIDE" { pendingOverride = true; continue }
            if t == "PAR" { continue }
            if !t.isEmpty {
                segments.append(ClauseSegment(text: t, waitForPrevious: pendingSeq, isOverride: pendingOverride))
                pendingSeq = false
                pendingOverride = false
            }
        }
        return segments
    }

    private func stripFillerPrefix(_ text: String) -> String {
        var s = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        let prefixes = ["please ", "can you ", "could you ", "hey commander ", "commander ", "hey camera ", "set ", "change ", "switch ", "turn ", "put ", "adjust ", "make "]
        var changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            for p in prefixes where lower.hasPrefix(p) {
                s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return s
    }

    private func extractScope(from text: String, registry: DirectiveRegistry) -> (String?, String) {
        let lower = text.lowercased()
        let aliases = heuristics.allScopeAliases

        // Build candidate map from both registry scopes and Layer 2 scope aliases
        var candidates: [(phrase: String, scope: String)] = []
        for s in registry.scopes {
            candidates.append((s.lowercased(), s))
        }
        for (alias, target) in aliases {
            candidates.append((alias.lowercased(), target))
        }
        candidates.sort { $0.phrase.count > $1.phrase.count }

        for (phrase, scope) in candidates {
            for pattern in ["on \(phrase)", "for \(phrase)", "\(phrase) to", "\(phrase)"] {
                if let range = lower.range(of: "\\b\(NSRegularExpression.escapedPattern(for: pattern))\\b", options: .regularExpression) {
                    var copy = text
                    let startIdx = copy.index(copy.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: range.lowerBound))
                    let endIdx = copy.index(copy.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: range.upperBound))
                    copy.removeSubrange(startIdx..<endIdx)
                    let rest = copy.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                    return (scope, rest)
                }
            }
        }
        return (nil, text)
    }

    private func parseSingleClause(
        _ clause: String,
        scope: String?,
        waitForPrevious: Bool,
        registry: DirectiveRegistry,
        memory: DirectiveMemory
    ) -> [DirectiveCommand] {
        let lower = clause.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        // 0. Read-only interrogative guardrail: questions must never trigger mutations.
        if DirectiveKnowledgeCatalog.isQuestionUtterance(clause),
           registry.resolve(actionID: DirectiveKnowledgeCatalog.explainActionID, scope: nil) != nil {
            return [DirectiveCommand(
                actionID: DirectiveKnowledgeCatalog.explainActionID,
                scope: nil,
                value: .text(clause),
                waitForPrevious: waitForPrevious
            )]
        }

        // 1. Layer 2 exact heuristic / idiom match (fastest path)
        if let exact = heuristics.matchExactRule(clause: lower, inferredScope: scope) {
            return exact.enumerated().map { idx, c in
                DirectiveCommand(
                    actionID: c.actionID, scope: c.scope, value: c.value,
                    waitForPrevious: idx == 0 ? (waitForPrevious || c.waitForPrevious) : c.waitForPrevious,
                    isUndo: c.isUndo, checkpointName: c.checkpointName
                )
            }
        }

        // 2. Targeted undo ("go back to previous aperture", "undo iso", "previous setting")
        if lower.contains("undo") || lower.contains("previous") || lower.contains("go back") || lower.contains("revert") {
            let matchedAction = findBestDescriptor(in: lower, registry: registry)?.id ?? "*"
            return [DirectiveCommand(actionID: matchedAction, scope: scope, waitForPrevious: waitForPrevious, isUndo: true)]
        }

        // 3. F-stop shorthand without saying "aperture" ("f/2.8", "f 4", "f4.5")
        if let fMatch = matchFStop(in: lower),
           let irisDesc = findDescriptor(matchingAny: ["iris", "aperture", "f-stop"], registry: registry) {
            return [DirectiveCommand(actionID: irisDesc.id, scope: scope, value: .text("f/\(fMatch)"), waitForPrevious: waitForPrevious)]
        }

        // 4. Kelvin shorthand ("3400k", "5600 kelvin")
        if let kelvin = matchKelvin(in: lower),
           let kDesc = findDescriptor(matchingAny: ["kelvin", "color_temp", "temperature"], registry: registry) {
            return [DirectiveCommand(actionID: kDesc.id, scope: scope, value: .number(kelvin), waitForPrevious: waitForPrevious)]
        }

        // 5. Shutter fraction shorthand ("1/125", "1/60", "shutter 1/250")
        if let shutter = matchShutterFraction(in: lower),
           let sDesc = findDescriptor(matchingAny: ["shutter", "shutter_speed"], registry: registry) {
            return [DirectiveCommand(actionID: sDesc.id, scope: scope, value: .text(shutter), waitForPrevious: waitForPrevious)]
        }

        // 6. Match against registered Layer 1 descriptor title, id suffix, or synonyms
        if let desc = findBestDescriptor(in: lower, registry: registry) {
            let val = parseValue(for: desc, in: lower)
            return [DirectiveCommand(actionID: desc.id, scope: scope, value: val, waitForPrevious: waitForPrevious)]
        }

        return []
    }

    private func findDescriptor(matchingAny keywords: [String], registry: DirectiveRegistry) -> DirectiveActionDescriptor? {
        registry.descriptors.first { d in
            let hay = ([d.id, d.title] + d.synonyms).joined(separator: " ").lowercased()
            return keywords.contains { hay.contains($0) }
        }
    }

    private func findBestDescriptor(in lower: String, registry: DirectiveRegistry) -> DirectiveActionDescriptor? {
        var best: (desc: DirectiveActionDescriptor, score: Int)? = nil
        for d in registry.descriptors {
            var score = 0
            let terms = [d.title.lowercased(), d.id.split(separator: ".").last.map(String.init)?.lowercased() ?? ""] + d.synonyms.map { $0.lowercased() }
            for term in terms where !term.isEmpty {
                if lower == term { score = max(score, 100 + term.count) }
                else if lower.range(of: "\\b\(NSRegularExpression.escapedPattern(for: term))\\b", options: .regularExpression) != nil {
                    score = max(score, 50 + term.count)
                }
            }
            if score > 0, best == nil || score > best!.score {
                best = (d, score)
            }
        }
        return best?.desc
    }

    private func parseValue(for descriptor: DirectiveActionDescriptor, in lower: String) -> DirectiveValue {
        // Check relative step phrases first ("up 2", "down 1", "up two thirds", "brighter", "decrease")
        if let delta = extractRelativeDelta(in: lower) {
            return .delta(delta)
        }
        switch descriptor.parameter {
        case .trigger:
            return .none
        case .toggle:
            if lower.contains("off") || lower.contains("disable") || lower.contains("stop") || lower.contains("unlock") {
                return .bool(false)
            }
            return .bool(true)
        case .discrete(let choices, _):
            // Boundary-aware choice match so "ISO 18000" never falsely matches "800".
            for choice in choices.sorted(by: { $0.count > $1.count }) {
                let escaped = NSRegularExpression.escapedPattern(for: choice.lowercased())
                if lower.range(of: "(?<![0-9a-zA-Z])\(escaped)(?![0-9a-zA-Z])", options: .regularExpression) != nil {
                    if let numeric = Double(choice) { return .number(numeric) }
                    return .text(choice)
                }
            }
            if let num = extractNumber(from: lower) {
                return .number(num)
            }
            return .text(lower)
        case .numeric(_, _, _):
            if let num = extractNumber(from: lower) {
                return .number(num)
            }
            return .none
        case .text:
            return .text(lower)
        }
    }

    private func extractRelativeDelta(in lower: String) -> Int? {
        let upWords = ["up", "increase", "raise", "plus", "higher", "more", "brighter", "bump"]
        let downWords = ["down", "decrease", "lower", "minus", "less", "darker", "drop", "dim"]
        let isUp = upWords.contains { lower.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
        let isDown = downWords.contains { lower.range(of: "\\b\($0)\\b", options: .regularExpression) != nil }
        guard isUp || isDown else { return nil }
        let sign = isDown ? -1 : 1
        if lower.contains("full stop") || lower.contains("one stop") || lower.contains("1 stop") { return sign * 3 }
        if lower.contains("two stops") || lower.contains("2 stops") { return sign * 6 }
        if lower.contains("two thirds") || lower.contains("2/3") || lower.contains("two clicks") { return sign * 2 }
        if lower.contains("one third") || lower.contains("a third") || lower.contains("1/3") || lower.contains("one click") { return sign * 1 }
        if let n = extractNumber(from: lower), n.isFinite {
            let rounded = n.rounded()
            if rounded >= 1 && rounded <= 1000, let steps = Int(exactly: rounded) {
                return sign * steps
            }
        }
        return sign * 1
    }

    private func matchFStop(in lower: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\bf\\s*/?\\s*([0-9]+(?:\\.[0-9]+)?)\\b"),
              let m = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
              let r = Range(m.range(at: 1), in: lower) else { return nil }
        return String(lower[r])
    }

    private func matchKelvin(in lower: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: "\\b([2-9][0-9]{3})\\s*(?:k|kelvin)\\b"),
              let m = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
              let r = Range(m.range(at: 1), in: lower) else { return nil }
        return Double(lower[r])
    }

    private func matchShutterFraction(in lower: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "\\b(1/[0-9]+)\\b"),
              let m = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
              let r = Range(m.range(at: 1), in: lower) else { return nil }
        return String(lower[r])
    }

    private func extractNumber(from text: String) -> Double? {
        let wordMap: [String: Double] = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "ten": 10]
        if let regex = try? NSRegularExpression(pattern: "(-?[0-9]+(?:\\.[0-9]+)?)"),
           let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let r = Range(m.range(at: 1), in: text) {
            return Double(text[r])
        }
        for (word, val) in wordMap {
            if text.range(of: "\\b\(word)\\b", options: .regularExpression) != nil { return val }
        }
        return nil
    }

    private func replaceCaseInsensitive(_ text: String, target: String, with replacement: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: target), options: [.caseInsensitive]) else {
            return text
        }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
    }
}

/// Recommended production brain: resolves crisp Layer 1/2 utterances in <1 ms locally,
/// escalating ambiguous/conversational speech to a pluggable LLM brain (Apple FoundationModels or OpenAI Realtime).
@MainActor public final class HybridDirectiveBrain: DirectiveBrain {
    public let name = "Hybrid"
    public var isAvailable: Bool { true }

    public let deterministic: DeterministicDirectiveBrain
    public var llmBrain: (any DirectiveBrain)?

    public init(heuristics: DirectiveHeuristicLayer, llmBrain: (any DirectiveBrain)? = nil) {
        self.deterministic = DeterministicDirectiveBrain(heuristics: heuristics)
        self.llmBrain = llmBrain
    }

    public func interpret(utterance: String, registry: DirectiveRegistry, memory: DirectiveMemory) async throws -> DirectivePlan {
        let fast = try await deterministic.interpret(utterance: utterance, registry: registry, memory: memory)
        if !fast.commands.isEmpty {
            return fast
        }
        if let llmBrain, llmBrain.isAvailable {
            let escalated = try await llmBrain.interpret(utterance: utterance, registry: registry, memory: memory)
            if !escalated.commands.isEmpty { return escalated }
        }
        return fast
    }
}
