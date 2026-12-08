import Foundation
import Observation

// MARK: - Layer 2: Composable Domain Lexicons & User Heuristics

/// A deterministic Layer 2 rule mapping natural spoken variations/idioms onto Layer 1 canonical commands.
public struct DirectiveHeuristicRule: Identifiable, Sendable {
    public let id: String
    public let phrases: [String]
    public let commands: [DirectiveCommand]
    public let description: String

    public init(id: String = UUID().uuidString, phrases: [String], commands: [DirectiveCommand], description: String = "") {
        self.id = id
        self.phrases = phrases.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        self.commands = commands
        self.description = description
    }

    public init(phrase: String, actionID: String, scope: String? = nil, value: DirectiveValue = .none, description: String = "") {
        self.init(
            phrases: [phrase],
            commands: [DirectiveCommand(actionID: actionID, scope: scope, value: value)],
            description: description
        )
    }
}

/// A named collection of Layer 2 heuristics for a specific domain (Universal, Film Set, Smart Home, or custom).
public struct DirectiveLexicon: Sendable {
    public let name: String
    public let rules: [DirectiveHeuristicRule]
    public let scopeAliases: [String: String]

    public init(name: String, rules: [DirectiveHeuristicRule], scopeAliases: [String: String] = [:]) {
        self.name = name
        self.rules = rules
        self.scopeAliases = scopeAliases
    }

    /// Universal voice idioms applicable to every consumer app.
    public static let universal = DirectiveLexicon(
        name: "Universal",
        rules: [
            DirectiveHeuristicRule(
                id: "universal.undo",
                phrases: ["undo", "go back", "go back to the previous setting", "previous setting", "revert", "undo that", "never mind"],
                commands: [DirectiveCommand(actionID: "*", isUndo: true)],
                description: "Reverts the most recent setting change"
            ),
            DirectiveHeuristicRule(
                id: "universal.backToOne",
                phrases: ["back to one", "reset to mark", "restore baseline"],
                commands: [DirectiveCommand(actionID: "*", checkpointName: "one")],
                description: "Restores the saved 'one' baseline checkpoint"
            )
        ]
    )

    /// Industry-standard 1st AD, Gaffer, and live-production cinematography callouts.
    public static let setProduction = DirectiveLexicon(
        name: "Film & Live Production",
        rules: [
            DirectiveHeuristicRule(
                id: "set.checkTheGate",
                phrases: ["check the gate", "gate check", "preflight check", "system check"],
                commands: [DirectiveCommand(actionID: "rig.gate_check")],
                description: "Audits camera readiness, batteries, clock/TC sync, and WB consistency"
            ),
            DirectiveHeuristicRule(
                id: "set.radioCheck",
                phrases: ["radio check", "comms check", "mic check", "status"],
                commands: [DirectiveCommand(actionID: "rig.radio_check")],
                description: "Confirms AirPod voice loop and active camera status"
            ),
            DirectiveHeuristicRule(
                id: "set.rollCamera",
                phrases: ["roll camera", "roll cameras", "camera speed", "start recording", "roll"],
                commands: [DirectiveCommand(actionID: "camera.record", value: .bool(true))],
                description: "Starts recording (safety-guarded by default)"
            ),
            DirectiveHeuristicRule(
                id: "set.cut",
                phrases: ["cut", "cut cameras", "stop recording"],
                commands: [DirectiveCommand(actionID: "camera.record", value: .bool(false))],
                description: "Stops recording (safety-guarded by default)"
            ),
            DirectiveHeuristicRule(
                id: "set.warmUp",
                phrases: ["warm it up", "warmer", "more warm"],
                commands: [DirectiveCommand(actionID: "camera.kelvin", value: .delta(2))],
                description: "Increases Kelvin by +200K"
            ),
            DirectiveHeuristicRule(
                id: "set.coolDown",
                phrases: ["cool it down", "cooler", "more cool"],
                commands: [DirectiveCommand(actionID: "camera.kelvin", value: .delta(-2))],
                description: "Decreases Kelvin by -200K"
            ),
            DirectiveHeuristicRule(
                id: "set.brighter",
                phrases: ["bring it up", "brighter", "up a third", "plus a third"],
                commands: [DirectiveCommand(actionID: "camera.iso", value: .delta(1))],
                description: "Steps ISO up +1/3 stop"
            ),
            DirectiveHeuristicRule(
                id: "set.darker",
                phrases: ["bring it down", "darker", "down a third", "minus a third"],
                commands: [DirectiveCommand(actionID: "camera.iso", value: .delta(-1))],
                description: "Steps ISO down -1/3 stop"
            ),
            DirectiveHeuristicRule(
                id: "set.openUp",
                phrases: ["open up", "open a third", "wider aperture"],
                commands: [DirectiveCommand(actionID: "camera.iris", value: .delta(-1))],
                description: "Opens iris by 1/3 stop"
            ),
            DirectiveHeuristicRule(
                id: "set.stopDown",
                phrases: ["close down", "close a third", "tighter aperture"],
                commands: [DirectiveCommand(actionID: "camera.iris", value: .delta(1))],
                description: "Closes iris by 1/3 stop"
            ),
            DirectiveHeuristicRule(
                id: "set.nightDash",
                phrases: ["night dash", "lights out", "amber mode", "bmw amber", "night mode"],
                commands: [DirectiveCommand(actionID: "ui.theme", value: .text("amber"))],
                description: "Switches cockpit to 605 nm Night Dash amber"
            ),
            DirectiveHeuristicRule(
                id: "set.studioDark",
                phrases: ["studio dark", "normal theme", "day mode"],
                commands: [DirectiveCommand(actionID: "ui.theme", value: .text("studio"))],
                description: "Switches cockpit to Studio Dark theme"
            ),
            DirectiveHeuristicRule(
                id: "set.linkAll",
                phrases: ["link all", "group all", "sync all cameras"],
                commands: [DirectiveCommand(actionID: "rig.link_all", value: .bool(true))],
                description: "Links all connected cameras for synchronized 1/3-stop stepping"
            ),
            DirectiveHeuristicRule(
                id: "set.unlinkAll",
                phrases: ["unlink", "unlink all", "solo mode"],
                commands: [DirectiveCommand(actionID: "rig.link_all", value: .bool(false))],
                description: "Returns to solo camera control"
            ),
            DirectiveHeuristicRule(
                id: "set.syncTime",
                phrases: ["sync time", "sync clocks", "jam timecode", "sync timecode"],
                commands: [DirectiveCommand(actionID: "rig.sync_time")],
                description: "Syncs camera clocks/timezones and jams timecode"
            ),
            DirectiveHeuristicRule(
                id: "set.batteryCheck",
                phrases: ["battery check", "check batteries", "power check"],
                commands: [DirectiveCommand(actionID: "rig.battery_check")],
                description: "Reads live battery percentages across connected cameras"
            ),
            DirectiveHeuristicRule(
                id: "set.lockScreen",
                phrases: ["lock screen", "screen lock"],
                commands: [DirectiveCommand(actionID: "ui.screen_lock", value: .bool(true))],
                description: "Locks cockpit orientation and hides chrome"
            ),
            DirectiveHeuristicRule(
                id: "set.holdExposure",
                phrases: ["hold exposure", "lock exposure"],
                commands: [DirectiveCommand(actionID: "ui.exposure_hold", value: .bool(true))],
                description: "Holds exposure to prevent accidental touches"
            )
        ],
        scopeAliases: [
            "a1": "ILCE-1", "alpha 1": "ILCE-1", "alpha one": "ILCE-1", "a one": "ILCE-1", "cam 1": "ILCE-1", "a cam": "ILCE-1",
            "fx30": "ILME-FX30", "fx 30": "ILME-FX30", "f x 30": "ILME-FX30", "cam 2": "ILME-FX30", "b cam": "ILME-FX30",
            "a7s3": "ILCE-7SM3", "a7s 3": "ILCE-7SM3", "a7s iii": "ILCE-7SM3", "seven s three": "ILCE-7SM3", "7s3": "ILCE-7SM3", "cam 3": "ILCE-7SM3", "c cam": "ILCE-7SM3",
            "a9": "ILCE-9M3", "a9 iii": "ILCE-9M3", "alpha 9": "ILCE-9M3",
            "all": "*", "all cameras": "*", "every camera": "*", "everyone": "*"
        ]
    )

    /// Example general consumer Smart Home lexicon illustrating domain portability.
    public static let smartHome = DirectiveLexicon(
        name: "Smart Home",
        rules: [
            DirectiveHeuristicRule(phrase: "movie night", actionID: "lights.brightness", value: .number(15), description: "Dims room lights to 15%"),
            DirectiveHeuristicRule(phrase: "lights out", actionID: "lights.power", value: .bool(false), description: "Turns lights off"),
            DirectiveHeuristicRule(phrase: "all on", actionID: "lights.power", value: .bool(true), description: "Turns lights on")
        ]
    )
}

/// Manages active Layer 2 lexicons, developer heuristics, and persisted user aliases.
@MainActor @Observable public final class DirectiveHeuristicLayer {
    public private(set) var lexicons: [DirectiveLexicon]
    public private(set) var customRules: [DirectiveHeuristicRule] = []
    public private(set) var userAliases: [String: String] = [:]

    private let defaultsKey: String?

    public init(lexicons: [DirectiveLexicon] = [.universal], persistenceKey: String? = nil) {
        self.lexicons = lexicons
        self.defaultsKey = persistenceKey
        if let persistenceKey,
           let saved = UserDefaults.standard.dictionary(forKey: persistenceKey) as? [String: String] {
            self.userAliases = saved
        }
    }

    public func addLexicon(_ lexicon: DirectiveLexicon) {
        lexicons.append(lexicon)
    }

    public func addRule(_ rule: DirectiveHeuristicRule) {
        customRules.append(rule)
    }

    /// Lets end users teach the app personal shorthand ("my stage look" -> "set kelvin 3400 and iso 3200").
    public func setUserAlias(phrase: String, expandsTo canonicalUtterance: String) {
        let key = phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        userAliases[key] = canonicalUtterance
        if let defaultsKey { UserDefaults.standard.set(userAliases, forKey: defaultsKey) }
    }

    public func removeUserAlias(phrase: String) {
        userAliases.removeValue(forKey: phrase.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
        if let defaultsKey { UserDefaults.standard.set(userAliases, forKey: defaultsKey) }
    }

    /// Expands user-defined verbal aliases before parsing.
    public func expandAliases(in utterance: String) -> String {
        var text = utterance
        for (alias, expansion) in userAliases.sorted(by: { $0.key.count > $1.key.count }) {
            if let range = text.range(of: alias, options: [.caseInsensitive]) {
                text.replaceSubrange(range, with: expansion)
            }
        }
        return text
    }

    public var allRules: [DirectiveHeuristicRule] {
        customRules + lexicons.flatMap(\.rules)
    }

    public var allScopeAliases: [String: String] {
        var merged: [String: String] = [:]
        for lex in lexicons {
            for (k, v) in lex.scopeAliases { merged[k.lowercased()] = v }
        }
        return merged
    }

    public func matchExactRule(clause: String, inferredScope: String?) -> [DirectiveCommand]? {
        let normalized = clause.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        for rule in allRules {
            if rule.phrases.contains(normalized) {
                return rule.commands.map { cmd in
                    DirectiveCommand(
                        actionID: cmd.actionID,
                        scope: cmd.scope ?? inferredScope,
                        value: cmd.value,
                        waitForPrevious: cmd.waitForPrevious,
                        isUndo: cmd.isUndo,
                        checkpointName: cmd.checkpointName
                    )
                }
            }
        }
        return nil
    }
}
