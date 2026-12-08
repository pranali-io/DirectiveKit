import Foundation
import Security

/// Minimal, zero-dependency Keychain store for optional cloud API keys (e.g., OpenAI Realtime).
/// Uses atomic update-or-add so key rotation never erases a working credential on write failure,
/// and never logs secrets.
public enum DirectiveKeychainStore {
    @discardableResult
    public static func save(secret: String, service: String = "com.directivekit.credentials", account: String) -> Bool {
        if secret.isEmpty {
            return delete(service: service, account: account)
        }
        guard let data = secret.data(using: .utf8) else { return false }
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = matchQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    public static func load(service: String = "com.directivekit.credentials", account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        _ = SecItemCopyMatching(query as CFDictionary, &result)
        guard result != nil,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    public static func hasSecret(service: String = "com.directivekit.credentials", account: String) -> Bool {
        load(service: service, account: account) != nil
    }

    @discardableResult
    public static func delete(service: String = "com.directivekit.credentials", account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Online OpenAI Realtime WebSocket brain (`wss://api.openai.com/v1/realtime` GA protocol).
/// Reads the API key exclusively from DirectiveKeychainStore (or an explicit runtime provider).
@MainActor public final class OpenAIRealtimeBrain: DirectiveBrain {
    public let name = "OpenAI Realtime"
    public let model: String
    private let keychainAccount: String
    private let keyProvider: @MainActor () -> String?
    private var webSocket: URLSessionWebSocketTask?
    private let session: URLSession

    public init(
        model: String = "gpt-realtime",
        keychainAccount: String = "openai.realtime.apikey",
        keyProvider: (@MainActor () -> String?)? = nil
    ) {
        self.model = model
        self.keychainAccount = keychainAccount
        self.keyProvider = keyProvider ?? { DirectiveKeychainStore.load(account: keychainAccount) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        self.session = URLSession(configuration: config)
    }

    public var isAvailable: Bool {
        guard let key = keyProvider(), !key.isEmpty else { return false }
        return true
    }

    /// Sends a live utterance over OpenAI's GA Realtime WebSocket session and parses structured DirectiveCommands.
    public func interpret(utterance: String, registry: DirectiveRegistry, memory: DirectiveMemory) async throws -> DirectivePlan {
        guard let apiKey = keyProvider(), !apiKey.isEmpty else {
            return DirectivePlan(utterance: utterance, commands: [], brainSource: name, explanation: "No OpenAI API key configured in Keychain")
        }
        guard let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "wss://api.openai.com/v1/realtime?model=\(encodedModel)") else {
            return DirectivePlan(utterance: utterance, commands: [], brainSource: name)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let ws = session.webSocketTask(with: request)
        self.webSocket = ws
        ws.resume()
        defer {
            ws.cancel(with: .normalClosure, reason: nil)
            self.webSocket = nil
        }

        let instructions = """
        You are DirectiveKit's real-time voice command planner. Reply ONLY with a raw JSON array of command objects (no markdown):
        [{"actionID":"string","scope":"string or null","valueType":"none|bool|number|text|delta","value":"any","waitForPrevious":false,"isUndo":false}]
        Handle mid-sentence overrides ("f/2.8 no wait f/4" -> ONLY f/4), undo ("previous setting" -> isUndo:true), and parallel vs sequential steps.
        \(registry.exportSchemaPrompt())
        \(memory.exportRecentContext())
        """

        let sessionUpdate: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "output_modalities": ["text"],
                "instructions": instructions
            ]
        ]
        try await sendJSON(sessionUpdate, over: ws)

        let itemCreate: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [["type": "input_text", "text": utterance]]
            ]
        ]
        try await sendJSON(itemCreate, over: ws)
        try await sendJSON(["type": "response.create", "response": ["output_modalities": ["text"]]], over: ws)

        var accumulated = ""
        var providerError: String?
        for _ in 0..<80 {
            let message = try await ws.receive()
            guard case .string(let text) = message,
                  let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            if (type == "response.output_text.delta" || type == "response.text.delta"), let delta = obj["delta"] as? String {
                accumulated += delta
            } else if type == "error" {
                let errObj = obj["error"] as? [String: Any]
                providerError = (errObj?["message"] as? String) ?? "OpenAI Realtime error"
                break
            } else if type == "response.done" {
                break
            }
        }
        let commands = DirectiveBrainJSONParser.parseCommands(from: accumulated)
        return DirectivePlan(utterance: utterance, commands: commands, brainSource: name, explanation: providerError)
    }

    private func sendJSON(_ object: [String: Any], over ws: URLSessionWebSocketTask) async throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await ws.send(.string(str))
    }
}
