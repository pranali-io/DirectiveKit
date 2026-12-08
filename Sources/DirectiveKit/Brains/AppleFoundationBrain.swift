import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// On-device Apple Intelligence brain powered by FoundationModels (iOS 26+ / macOS 26+).
/// Runs 100% offline with zero API keys and zero cloud latency; gracefully reports unavailable on older OS/hardware.
@MainActor public final class AppleFoundationBrain: DirectiveBrain {
    public let name = "Apple On-Device"

    public init() {}

    public var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    public func interpret(utterance: String, registry: DirectiveRegistry, memory: DirectiveMemory) async throws -> DirectivePlan {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *), SystemLanguageModel.default.isAvailable {
            let instructions = """
            You are DirectiveKit's real-time voice command planner. Convert the user's spoken utterance into a JSON array of command objects.
            Return ONLY raw JSON array (no markdown fences). Schema per item:
            {"actionID":"string","scope":"string or null","valueType":"none|bool|number|text|delta","value":"any","waitForPrevious":false,"isUndo":false}
            Rules:
            - Respect mid-sentence corrections ("f/2.8, no wait f/4" -> emit ONLY f/4).
            - Use "isUndo":true when user says "go back", "previous setting", or "undo".
            - Use "waitForPrevious":true ONLY when order matters ("then...").
            - Use "*" for scope when user says "all cameras" or "every".
            \(registry.exportSchemaPrompt())
            \(memory.exportRecentContext())
            """
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(to: utterance)
            let commands = DirectiveBrainJSONParser.parseCommands(from: response.content)
            return DirectivePlan(utterance: utterance, commands: commands, brainSource: name)
        }
        #endif
        return DirectivePlan(utterance: utterance, commands: [], brainSource: name, explanation: "Apple FoundationModels unavailable")
    }
}

/// Shared JSON command extractor used by AppleFoundationBrain and OpenAIRealtimeBrain.
public enum DirectiveBrainJSONParser {
    private struct WireCmd: Decodable {
        let actionID: String
        let scope: String?
        let valueType: String?
        let value: WireValue?
        let waitForPrevious: Bool?
        let isUndo: Bool?
        let checkpointName: String?
    }

    private enum WireValue: Decodable {
        case bool(Bool), number(Double), string(String), null
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if c.decodeNil() { self = .null }
            else if let b = try? c.decode(Bool.self) { self = .bool(b) }
            else if let d = try? c.decode(Double.self) { self = .number(d) }
            else if let s = try? c.decode(String.self) { self = .string(s) }
            else { self = .null }
        }
    }

    public static func parseCommands(from raw: String) -> [DirectiveCommand] {
        guard let start = raw.firstIndex(of: "["), let end = raw.lastIndex(of: "]"), start <= end else { return [] }
        let slice = String(raw[start...end])
        guard let data = slice.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([WireCmd].self, from: data) else { return [] }
        return decoded.map { item in
            let directiveValue: DirectiveValue
            switch (item.valueType?.lowercased(), item.value) {
            case ("delta", .number(let n)) where n.isFinite && abs(n) <= 10_000:
                directiveValue = .delta(Int(n.rounded()))
            case ("delta", _):
                directiveValue = .none
            case ("bool", .bool(let b)): directiveValue = .bool(b)
            case ("number", .number(let n)) where n.isFinite: directiveValue = .number(n)
            case ("text", .string(let s)): directiveValue = .text(s)
            case (_, .bool(let b)): directiveValue = .bool(b)
            case (_, .number(let n)) where n.isFinite: directiveValue = .number(n)
            case (_, .string(let s)): directiveValue = .text(s)
            default: directiveValue = .none
            }
            return DirectiveCommand(
                actionID: item.actionID,
                scope: item.scope,
                value: directiveValue,
                waitForPrevious: item.waitForPrevious ?? false,
                isUndo: item.isUndo ?? false,
                checkpointName: item.checkpointName
            )
        }
    }
}
