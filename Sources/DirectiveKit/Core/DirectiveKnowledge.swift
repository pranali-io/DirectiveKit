import Foundation
import Observation

/// A registered UI feature or control explanation for read-only Q&A.
public struct DirectiveTopicDescriptor: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let category: String
    public let aliases: [String]
    public let explanation: String
    public let relatedActionID: String?

    public init(
        id: String,
        title: String,
        category: String = "",
        aliases: [String] = [],
        explanation: String,
        relatedActionID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.category = category
        self.aliases = aliases
        self.explanation = explanation
        self.relatedActionID = relatedActionID
    }
}

/// The resolved answer for a read-only UI feature question.
public struct DirectiveKnowledgeAnswer: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let topicID: String
    public let title: String
    public let explanation: String
    public let relatedActionID: String?
    public let confidence: Double

    public init(
        id: UUID = UUID(),
        topicID: String,
        title: String,
        explanation: String,
        relatedActionID: String? = nil,
        confidence: Double
    ) {
        self.id = id
        self.topicID = topicID
        self.title = title
        self.explanation = explanation
        self.relatedActionID = relatedActionID
        self.confidence = confidence
    }
}

/// Read-only Q&A catalog for DirectiveKit. Resolves spoken or typed questions about any registered
/// UI feature or action without triggering state mutations.
@MainActor @Observable public final class DirectiveKnowledgeCatalog {
    public static let explainActionID = "directive.explain"

    public private(set) var topics: [DirectiveTopicDescriptor] = []

    public init() {}

    public func register(_ topic: DirectiveTopicDescriptor) {
        topics.removeAll { $0.id == topic.id }
        topics.append(topic)
    }

    public func register(_ newTopics: [DirectiveTopicDescriptor]) {
        for topic in newTopics {
            register(topic)
        }
    }

    public func clear() {
        topics.removeAll()
    }

    /// Detects interrogative/explanatory utterances before imperative command matching so
    /// questions like "what does export fcpxml mean?" never mutate app state.
    public static func isQuestionUtterance(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()

        // Explicit polite imperative requests ("Could you export the clip?", "Can you analyze?")
        // remain actionable commands unless they ask for an explanation.
        let politeActionPrefix = #"^(?:please\s+)?(?:could|would|can|will)\s+you\b"#
        let questionPatterns = [
            #"^(?:please\s+)?(?:what(?:'s|\s+is|\s+are|\s+does|\s+do)?|how(?:\s+does|\s+do|\s+to|\s+can\s+i)?|why(?:\s+does|\s+is|\s+are)?|explain|describe|define|tell\s+me\s+about|help\s+with|meaning\s+of|what\s+is\s+the\s+meaning\s+of)\b"#,
            #"\bwhat\s+(?:does|do|is)\b.+\b(?:mean|do|for)\b"#,
            #"\bmeaning\s+of\b"#,
            #"\bexplain\s+(?:the\s+)?\w+"#,
            #"^(?:is|are|does|should)\s+(?!you\b|not\b)\S+"#,
            #"^(?:do|can|will|would)\s+(?!you\b|not\b|n['’]?t\b).+\b(?:mean|work|include|support|affect|change|keep|apply|preserve|use|save|export|run|need|require|help|remove|reduce|increase|fix)\b"#
        ]
        for pattern in questionPatterns {
            if lower.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }
        if lower.range(of: politeActionPrefix, options: .regularExpression) != nil {
            return false
        }
        return trimmed.hasSuffix("?")
    }

    /// Resolves the best-matching topic or registered action summary for a user question.
    public func answer(for utterance: String, registry: DirectiveRegistry) -> DirectiveKnowledgeAnswer? {
        let subject = Self.extractSubject(from: utterance)
        let subjectTokens = Self.tokens(in: subject)
        guard !subject.isEmpty else { return nil }

        var candidates: [DirectiveTopicDescriptor] = topics
        let existingTitles = Set(topics.map { $0.title.lowercased() })
        for action in registry.descriptors where action.id != Self.explainActionID && !action.summary.isEmpty {
            if !existingTitles.contains(action.title.lowercased()) {
                candidates.append(DirectiveTopicDescriptor(
                    id: "action.\(action.id)",
                    title: action.title,
                    category: "",
                    aliases: action.synonyms,
                    explanation: action.summary,
                    relatedActionID: action.id
                ))
            }
        }

        var best: (topic: DirectiveTopicDescriptor, score: Double)?
        for topic in candidates {
            let score = Self.score(topic: topic, subject: subject, subjectTokens: subjectTokens)
            if score >= 0.42, best == nil || score > best!.score {
                best = (topic, score)
            }
        }

        guard let best else { return nil }
        return DirectiveKnowledgeAnswer(
            topicID: best.topic.id,
            title: best.topic.title,
            explanation: best.topic.explanation,
            relatedActionID: best.topic.relatedActionID,
            confidence: min(1.0, best.score)
        )
    }

    static func extractSubject(from utterance: String) -> String {
        var text = utterance
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))

        let leadingPrefixes = [
            "please ", "can you ", "could you ", "tell me ", "explain ", "describe ", "define ",
            "help with ", "what is the meaning of ", "what's the meaning of ", "meaning of ",
            "what does ", "what do ", "what is ", "what are ", "what's ", "whats ",
            "how does ", "how do ", "how to ", "why does ", "why is ", "why are "
        ]
        var changed = true
        while changed {
            changed = false
            for prefix in leadingPrefixes where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
                changed = true
                break
            }
        }

        let trailingSuffixes = [
            " mean", " means", " do", " work", " works", " for", " feature", " option", " setting", " button", " toggle"
        ]
        changed = true
        while changed {
            changed = false
            for suffix in trailingSuffixes where text.hasSuffix(suffix) {
                text = String(text.dropLast(suffix.count))
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
                changed = true
                break
            }
        }

        if text.hasPrefix("the ") {
            text = String(text.dropFirst(4))
        } else if text.hasPrefix("a ") {
            text = String(text.dropFirst(2))
        }
        return text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
    }

    private static func tokens(in text: String) -> [String] {
        let stopWords: Set<String> = [
            "the", "a", "an", "in", "on", "of", "to", "for", "and", "or", "is", "are", "does", "do",
            "mean", "means", "setting", "option", "feature", "button", "mode", "control"
        ]
        return text
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0) }
    }

    private static func score(topic: DirectiveTopicDescriptor, subject: String, subjectTokens: [String]) -> Double {
        let normalizedTitle = normalizePhrase(topic.title)
        let normalizedAliases = topic.aliases.map(normalizePhrase)
        let normalizedSubject = normalizePhrase(subject)

        if normalizedSubject == normalizedTitle || normalizedAliases.contains(normalizedSubject) {
            return 1.0
        }
        if !normalizedSubject.isEmpty {
            if containsWholePhrase(normalizedTitle, phrase: normalizedSubject) ||
                normalizedAliases.contains(where: { containsWholePhrase($0, phrase: normalizedSubject) }) {
                return 0.90
            }
            if containsWholePhrase(normalizedSubject, phrase: normalizedTitle) ||
                normalizedAliases.contains(where: { !$0.isEmpty && containsWholePhrase(normalizedSubject, phrase: $0) }) {
                return 0.85
            }
        }

        let topicTokens = tokens(in: ([topic.title, topic.category] + topic.aliases).joined(separator: " "))
        guard !subjectTokens.isEmpty, !topicTokens.isEmpty else { return 0 }

        var matchedWeight = 0.0
        for queryToken in subjectTokens {
            var bestTokenMatch = 0.0
            for candidateToken in topicTokens {
                if queryToken == candidateToken {
                    bestTokenMatch = max(bestTokenMatch, 1.0)
                } else if candidateToken.hasPrefix(queryToken) || queryToken.hasPrefix(candidateToken),
                          min(queryToken.count, candidateToken.count) >= 4 {
                    bestTokenMatch = max(bestTokenMatch, 0.80)
                } else {
                    let sim = similarity(queryToken, candidateToken)
                    if sim >= 0.72 {
                        bestTokenMatch = max(bestTokenMatch, sim * 0.75)
                    }
                }
            }
            matchedWeight += bestTokenMatch
        }

        let precision = matchedWeight / Double(subjectTokens.count)
        let titleTokens = tokens(in: topic.title)
        let titleCoverage = titleTokens.isEmpty ? 0.0 : min(1.0, matchedWeight / Double(titleTokens.count))
        return (precision * 0.65) + (titleCoverage * 0.35)
    }

    private static func normalizePhrase(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func containsWholePhrase(_ haystack: String, phrase: String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: phrase)
        return haystack.range(of: "(?:^|\\b)\(escaped)(?:\\b|$)", options: .regularExpression) != nil
    }

    private static func similarity(_ a: String, _ b: String) -> Double {
        let lhs = Array(a)
        let rhs = Array(b)
        let maxLen = max(lhs.count, rhs.count)
        guard maxLen > 0 else { return 1.0 }
        var prev = Array(0...rhs.count)
        for i in 1...lhs.count {
            var curr = [i] + Array(repeating: 0, count: rhs.count)
            for j in 1...rhs.count {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = curr
        }
        return 1.0 - (Double(prev[rhs.count]) / Double(maxLen))
    }
}
