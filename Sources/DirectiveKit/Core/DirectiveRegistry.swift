import Foundation
import Observation

/// Live Layer 1 capability registry. SwiftUI views automatically register and unregister
/// actions on appear/disappear; headless hardware controllers can register directly.
@MainActor @Observable public final class DirectiveRegistry {
    public typealias ActionHandler = @MainActor (DirectiveInvocation) async throws -> DirectiveActionOutcome

    public struct Entry {
        public let token: UUID
        public let descriptor: DirectiveActionDescriptor
        public let handler: ActionHandler
        public let currentValueProvider: (@MainActor () -> DirectiveValue)?
    }

    private var entriesByKey: [String: Entry] = [:]
    public private(set) var enabledGuards: Set<String> = []
    public private(set) var activeFocusScope: String?

    public init() {}

    public var descriptors: [DirectiveActionDescriptor] {
        entriesByKey.values.map(\.descriptor).sorted { $0.qualifiedKey < $1.qualifiedKey }
    }

    public var scopes: [String] {
        Array(Set(entriesByKey.values.compactMap { $0.descriptor.scope })).sorted()
    }

    public func setFocusScope(_ scope: String?) {
        activeFocusScope = scope
    }

    public func setGuard(_ key: String, enabled: Bool) {
        if enabled { enabledGuards.insert(key) } else { enabledGuards.remove(key) }
    }

    public func isGuardEnabled(_ key: String?) -> Bool {
        guard let key else { return false }
        return enabledGuards.contains(key)
    }

    @discardableResult
    public func register(
        _ descriptor: DirectiveActionDescriptor,
        currentValue: (@MainActor () -> DirectiveValue)? = nil,
        handler: @escaping ActionHandler
    ) -> UUID {
        let token = UUID()
        entriesByKey[descriptor.qualifiedKey] = Entry(
            token: token,
            descriptor: descriptor,
            handler: handler,
            currentValueProvider: currentValue
        )
        return token
    }

    public func unregister(id: String, scope: String? = nil, token: UUID? = nil) {
        let key = (scope.map { $0.isEmpty ? id : "\($0)::\(id)" }) ?? id
        if let token, entriesByKey[key]?.token != token {
            return // Another mounted view owns this key now.
        }
        entriesByKey.removeValue(forKey: key)
    }

    public func clearAll() {
        entriesByKey.removeAll()
    }

    public func unregisterAll(inScope scope: String) {
        let prefix = "\(scope)::"
        for key in Array(entriesByKey.keys) where key.hasPrefix(prefix) {
            entriesByKey.removeValue(forKey: key)
        }
    }

    /// Resolves the best matching registered entry for an (actionID, scope) pair.
    /// Strict safety rule: if an explicit non-empty scope is requested for a scoped capability,
    /// ONLY that exact scope matches (never silently falls back to a different device/scope).
    /// Purely global actions (registered only without any scope, e.g., `rig.gate_check`) still resolve globally.
    public func resolve(actionID: String, scope: String?) -> Entry? {
        if let scope, !scope.isEmpty {
            if let exact = entriesByKey["\(scope)::\(actionID)"] {
                return exact
            }
            // Allow purely global actions (zero scoped entries for this actionID) to resolve even if ambient scope was carried
            let hasScopedEntries = entriesByKey.values.contains { $0.descriptor.id == actionID && $0.descriptor.scope != nil }
            if !hasScopedEntries, let global = entriesByKey[actionID] {
                return global
            }
            return nil
        }
        if let focus = activeFocusScope, let focused = entriesByKey["\(focus)::\(actionID)"] {
            return focused
        }
        if let global = entriesByKey[actionID] {
            return global
        }
        let matching = entriesByKey.values.filter { $0.descriptor.id == actionID }
        if matching.count == 1 { return matching[0] }
        return nil
    }

    /// Resolves all entries for an actionID across all registered scopes (used for "all cameras", "every light").
    public func resolveAllScopes(actionID: String) -> [Entry] {
        entriesByKey.values
            .filter { $0.descriptor.id == actionID }
            .sorted { ($0.descriptor.scope ?? "") < ($1.descriptor.scope ?? "") }
    }

    /// Captures a snapshot of current values across all registered stateful actions (for "back to one").
    public func captureSnapshot() -> [String: DirectiveValue] {
        var out: [String: DirectiveValue] = [:]
        for (key, entry) in entriesByKey {
            if let provider = entry.currentValueProvider {
                out[key] = provider()
            }
        }
        return out
    }

    /// Exports a compact, LLM-friendly capability catalog for Apple FoundationModels or OpenAI Realtime.
    public func exportSchemaPrompt() -> String {
        var lines: [String] = []
        lines.append("Available scopes: \(scopes.isEmpty ? "global" : scopes.joined(separator: ", ")) (focused: \(activeFocusScope ?? "none"))")
        for d in descriptors {
            let scopeTag = d.scope.map { "[\($0)] " } ?? ""
            let paramDesc: String
            switch d.parameter {
            case .trigger: paramDesc = "trigger"
            case .toggle: paramDesc = "bool(on/off)"
            case .discrete(let choices, let unit):
                let sample = choices.prefix(12).joined(separator: ",")
                paramDesc = "choices[\(sample)\(choices.count > 12 ? ",..." : "")]\(unit.map { " \($0)" } ?? "")"
            case .numeric(let range, let step, let unit):
                paramDesc = "number(\(range.lowerBound)...\(range.upperBound), step \(step)\(unit.map { " \($0)" } ?? ""))"
            case .text: paramDesc = "text"
            }
            let syn = d.synonyms.isEmpty ? "" : " aliases=\(d.synonyms.joined(separator: "/"))"
            lines.append("- \(scopeTag)\(d.id) (\(d.title)): \(paramDesc)\(syn) safety=\(d.safety.rawValue)")
        }
        return lines.joined(separator: "\n")
    }
}
