import Foundation

/// Ordered execution keeps later effects from running after a blocker.
public enum DirectiveJourneyPace: Sendable, Equatable {
    case guided
    case immediate
}

public struct DirectiveJourneyRequest: Sendable, Equatable {
    public let utterance: String
    public let pace: DirectiveJourneyPace

    /// Only an explicit phrase at the edge of the request changes pacing.
    /// For example, "set shutter fast" retains "fast" as part of the instruction.
    public init(_ input: String) {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.!?:"))
        let text = input.trimmingCharacters(in: trim)
        let phases = "as fast as possible|as soon as possible|without pausing|right now|immediately|quickly|urgent|asap|fast"
        let explicit = #"(?i)^(?:please\s+)?(?:"# + phases + #")(?:\s*[,:]\s*|\s+)|(?:[,:]\s*|\s+)(?:right now|asap|as fast as possible|as soon as possible|without pausing|immediately)$|[,:]\s*(?:fast|quickly|urgent)$"#
        if let range = text.range(of: explicit, options: .regularExpression) {
            let remainder = text.replacingCharacters(in: range, with: "").trimmingCharacters(in: trim)
            if !remainder.isEmpty {
                utterance = remainder
                pace = .immediate
                return
            }
        }
        utterance = text
        pace = .guided
    }
}

public struct DirectiveJourneyProgress: Equatable, Sendable {
    public let totalSteps: Int
    public let activeStep: String?
    public let results: [DirectiveExecutionResult]
}

enum DirectiveJourney {
    static let unresolvedAction = "directive.unresolved-clause"
}
