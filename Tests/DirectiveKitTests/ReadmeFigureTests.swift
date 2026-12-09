import Foundation
import Testing
@testable import DirectiveKit

// The README's first figure draws two apps, a forecast and a patient's orders, each carrying out
// one long sentence across several screens. Each sentence is run here, through the offline rules brain, against controls registered
// the way those apps would register them: by the app's store, which outlives any one screen, so a
// sentence can reach a screen that is not open yet. If a test here changes, the figure in
// docs/diagrams/apps.mjs changes with it. The third app here, a deal board, is not drawn: it covers
// a target named once and kept by the focus scope, and an action that waits for confirmation.

// MARK: - A forecast

@MainActor private final class ForecastApp {
    var open: String?
    var week = 41
    var measure = "count"
    var growth = 4
    var scenarios: [String] = []
    var handlerRuns = 0

    /// Layer 2: what this team says. "By amount" means the measure.
    static let lexicon = DirectiveLexicon(name: "Forecast", rules: [
        DirectiveHeuristicRule(phrase: "by amount", actionID: "forecast.measure", value: .text("amount")),
        DirectiveHeuristicRule(phrase: "by count", actionID: "forecast.measure", value: .text("count")),
    ])

    func register(in engine: DirectiveEngine) {
        let r = engine.registry
        r.register(DirectiveActionDescriptor(id: "forecast.open", parameter: .discrete(choices: ["East", "West", "South", "North"]), isReadOnlyCheck: true)) { inv in
            self.handlerRuns += 1
            guard let region = inv.value.asString else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "Which forecast?") }
            self.open = region
            return DirectiveActionOutcome(spokenSummary: region)
        }
        r.register(DirectiveActionDescriptor(id: "forecast.week", parameter: .numeric(range: 1...52)), currentValue: { .number(Double(self.week)) }) { inv in
            self.handlerRuns += 1
            guard self.open != nil, let n = inv.value.asInt else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "No forecast open") }
            let prev = self.week
            self.week = n
            return DirectiveActionOutcome(spokenSummary: "Week \(n)", previousValue: .number(Double(prev)), appliedValue: .number(Double(n)))
        }
        r.register(DirectiveActionDescriptor(id: "forecast.measure", parameter: .discrete(choices: ["count", "amount"])), currentValue: { .text(self.measure) }) { inv in
            self.handlerRuns += 1
            guard self.open != nil, let s = inv.value.asString else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "No forecast open") }
            let prev = self.measure
            self.measure = s
            return DirectiveActionOutcome(spokenSummary: "By \(s)", previousValue: .text(prev), appliedValue: .text(s))
        }
        r.register(DirectiveActionDescriptor(id: "forecast.growth", parameter: .numeric(range: 0...20, unit: "%")), currentValue: { .number(Double(self.growth)) }) { inv in
            self.handlerRuns += 1
            guard self.open != nil else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "No forecast open") }
            let prev = self.growth
            if let step = inv.value.asDelta { self.growth = min(20, max(0, prev + step)) } // "up 2": a step from wherever it stands
            else if let n = inv.value.asInt { self.growth = n }
            return DirectiveActionOutcome(spokenSummary: "Growth \(self.growth) percent", previousValue: .number(Double(prev)), appliedValue: .number(Double(self.growth)))
        }
        r.register(DirectiveActionDescriptor(id: "forecast.save_as", synonyms: ["save as", "save it as"], parameter: .text())) { inv in
            self.handlerRuns += 1
            // A text control is handed the clause as it was said, lower-cased; the app takes its name from it.
            let name = (inv.value.asString ?? "").replacingOccurrences(of: "save it as ", with: "").replacingOccurrences(of: "save as ", with: "").capitalized
            guard self.open != nil, !name.isEmpty else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "Nothing to save") }
            self.scenarios.append(name)
            return DirectiveActionOutcome(spokenSummary: "Saved \(name)")
        }
    }
}

@Test @MainActor func forecastSentenceOpensThenSetsThreeControlsThenSaves() async throws {
    let engine = DirectiveEngine(lexicons: [.universal, ForecastApp.lexicon], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let app = ForecastApp()
    app.register(in: engine)

    let sentence = "Open the West forecast, then week 38, by amount, growth up 2, then save as Plan B"

    // While it is still being said, a plan can be read from the words so far. Reading one runs nothing.
    let heard = try await engine.hybridBrain.interpret(utterance: "Open the West forecast", registry: engine.registry, memory: engine.memory)
    #expect(heard.commands.map(\.actionID) == ["forecast.open"])
    #expect(heard.commands.first?.value == .text("West"))
    let more = try await engine.hybridBrain.interpret(utterance: "Open the West forecast, then week 38, by amo", registry: engine.registry, memory: engine.memory)
    #expect(more.commands.map(\.actionID) == ["forecast.open", "forecast.week"])
    #expect(app.handlerRuns == 0)
    #expect(app.open == nil)

    let plan = try await engine.hybridBrain.interpret(utterance: sentence, registry: engine.registry, memory: engine.memory)
    #expect(plan.brainSource == "Deterministic")
    #expect(plan.commands.map(\.actionID) == ["forecast.open", "forecast.week", "forecast.measure", "forecast.growth", "forecast.save_as"])
    #expect(plan.commands[3].value == .delta(2))
    let (waves, superseded) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.map(\.count) == [1, 3, 1]) // each "then" starts a wave that waits for the one before
    #expect(superseded.isEmpty)

    let results = await engine.process(utterance: sentence)
    #expect(results.map(\.status) == Array(repeating: .executed, count: 5))
    #expect(results.map(\.waveIndex) == [0, 1, 1, 1, 2])
    #expect(app.open == "West")
    #expect(app.week == 38)
    #expect(app.measure == "amount")
    #expect(app.growth == 6) // 4, up 2
    #expect(app.scenarios == ["Plan B"])
    #expect(app.handlerRuns == 5)
}

// MARK: - Orders in a patient's chart

@MainActor private final class ClinicApp {
    let queue = ["Chen", "Diaz"]
    var open: String?
    var screen = "schedule"
    var ordered: Set<String> = []
    var fasting = false
    var signed = false

    func register(in engine: DirectiveEngine) {
        let r = engine.registry
        r.register(DirectiveActionDescriptor(id: "schedule.next_patient", isReadOnlyCheck: true)) { _ in
            let next = self.open.flatMap { self.queue.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            guard next < self.queue.count else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "No one waiting") }
            self.open = self.queue[next]
            self.screen = "chart"
            return DirectiveActionOutcome(spokenSummary: self.queue[next])
        }
        r.register(DirectiveActionDescriptor(id: "chart.orders", isReadOnlyCheck: true)) { _ in
            guard self.open != nil else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "No chart open") }
            self.screen = "orders"
            return DirectiveActionOutcome(spokenSummary: "Orders")
        }
        for test in ["A1c", "Lipids", "TSH"] {
            r.register(DirectiveActionDescriptor(id: "orders.\(test.lowercased())", title: test, parameter: .toggle), currentValue: { .bool(self.ordered.contains(test)) }) { inv in
                guard self.screen == "orders" else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "Orders are not open") }
                let prev = self.ordered.contains(test)
                if inv.value.asBool ?? true { self.ordered.insert(test) } else { self.ordered.remove(test) }
                return DirectiveActionOutcome(spokenSummary: test, previousValue: .bool(prev), appliedValue: .bool(self.ordered.contains(test)))
            }
        }
        r.register(DirectiveActionDescriptor(id: "orders.fasting", parameter: .toggle), currentValue: { .bool(self.fasting) }) { inv in
            guard self.screen == "orders" else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "Orders are not open") }
            let prev = self.fasting
            self.fasting = inv.value.asBool ?? true
            return DirectiveActionOutcome(spokenSummary: "Fasting", previousValue: .bool(prev), appliedValue: .bool(self.fasting))
        }
        // Signing an order is guarded: voice may not do it until the app turns that guard on.
        r.register(DirectiveActionDescriptor(id: "orders.sign", safety: .guarded, guardKey: "clinic.voice_sign")) { _ in
            self.signed = true
            return DirectiveActionOutcome(spokenSummary: "Signed")
        }
    }
}

@Test @MainActor func ordersSentenceCrossesThreeScreensAndIsRefusedAtSign() async throws {
    let engine = DirectiveEngine(lexicons: [.universal], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let app = ClinicApp()
    app.register(in: engine)

    let sentence = "Next patient, then orders, then A1c, lipids, fasting, then sign"
    let plan = try await engine.hybridBrain.interpret(utterance: sentence, registry: engine.registry, memory: engine.memory)
    #expect(plan.commands.map(\.actionID) == ["schedule.next_patient", "chart.orders", "orders.a1c", "orders.lipids", "orders.fasting", "orders.sign"])
    let (waves, _) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.map(\.count) == [1, 1, 3, 1])

    let results = await engine.process(utterance: sentence)
    #expect(results.map(\.status) == [.executed, .executed, .executed, .executed, .executed, .blockedBySafety])
    #expect(results.map(\.waveIndex) == [0, 1, 2, 2, 2, 3])
    #expect(app.open == "Chen")
    #expect(app.screen == "orders") // each wave found the screen the wave before it opened
    #expect(app.ordered == ["A1c", "Lipids"])
    #expect(app.fasting)
    #expect(!app.signed) // prepared, not signed

    // The same words sign once the app has turned the guard on.
    engine.registry.setGuard("clinic.voice_sign", enabled: true)
    let again = await engine.process(utterance: "sign")
    #expect(again.map(\.status) == [.executed])
    #expect(app.signed)
}

// MARK: - A property deal

@MainActor private final class DealBoard {
    var stage: [String: String] = ["48 Pine": "active", "12 Oak": "active", "7 Birch": "active", "3 Elm": "pending"]
    var earnest: [String: Int] = [:]
    var closing: [String: String] = [:]
    var notified: [String] = []
    var open: String?

    /// Layer 2: a stage said on its own moves the deal in focus to that stage.
    static let lexicon = DirectiveLexicon(name: "Deals", rules: ["active", "pending", "closed"].map {
        DirectiveHeuristicRule(phrase: $0, actionID: "deal.stage", value: .text($0))
    })

    func register(in engine: DirectiveEngine) {
        let r = engine.registry
        for deal in stage.keys.sorted() {
            r.register(DirectiveActionDescriptor(id: "deal.open", scope: deal, isReadOnlyCheck: true)) { _ in
                self.open = deal
                r.setFocusScope(deal) // the deal on screen is the one later words mean
                return DirectiveActionOutcome(spokenSummary: deal)
            }
            r.register(DirectiveActionDescriptor(id: "deal.stage", scope: deal, parameter: .discrete(choices: ["active", "pending", "closed"])), currentValue: { .text(self.stage[deal] ?? "") }) { inv in
                let prev = self.stage[deal] ?? ""
                if let s = inv.value.asString { self.stage[deal] = s }
                return DirectiveActionOutcome(spokenSummary: "\(deal) \(self.stage[deal] ?? "")", previousValue: .text(prev), appliedValue: inv.value)
            }
            r.register(DirectiveActionDescriptor(id: "deal.earnest", scope: deal, parameter: .numeric(range: 0...1_000_000)), currentValue: { .number(Double(self.earnest[deal] ?? 0)) }) { inv in
                let prev = self.earnest[deal] ?? 0
                if let n = inv.value.asInt { self.earnest[deal] = n }
                return DirectiveActionOutcome(spokenSummary: "Earnest \(self.earnest[deal] ?? 0)", previousValue: .number(Double(prev)), appliedValue: inv.value)
            }
            r.register(DirectiveActionDescriptor(id: "deal.closing", scope: deal, parameter: .text()), currentValue: { .text(self.closing[deal] ?? "") }) { inv in
                let prev = self.closing[deal] ?? ""
                let day = (inv.value.asString ?? "").replacingOccurrences(of: "closing ", with: "").capitalized
                self.closing[deal] = day
                return DirectiveActionOutcome(spokenSummary: "Closing \(day)", previousValue: .text(prev), appliedValue: .text(day))
            }
            r.register(DirectiveActionDescriptor(id: "deal.notify_buyers", scope: deal, synonyms: ["notify the buyers", "notify"], safety: .confirm)) { _ in
                self.notified.append(deal)
                return DirectiveActionOutcome(spokenSummary: "Sent to buyers")
            }
        }
    }
}

@Test @MainActor func dealSentenceKeepsOneDealAcrossThreeWavesAndWaitsToSend() async throws {
    let engine = DirectiveEngine(lexicons: [.universal, DealBoard.lexicon], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let board = DealBoard()
    board.register(in: engine)

    let sentence = "Open 12 Oak, then pending, earnest 5000, closing June 6, then notify the buyers"

    // The first clause is enough to know which deal is meant, before anything runs.
    let heard = try await engine.hybridBrain.interpret(utterance: "Open 12 Oak", registry: engine.registry, memory: engine.memory)
    #expect(heard.commands.map(\.actionID) == ["deal.open"])
    #expect(heard.commands.first?.scope == "12 Oak")
    #expect(board.open == nil)

    let plan = try await engine.hybridBrain.interpret(utterance: sentence, registry: engine.registry, memory: engine.memory)
    #expect(plan.commands.map(\.actionID) == ["deal.open", "deal.stage", "deal.earnest", "deal.closing", "deal.notify_buyers"])
    #expect(plan.commands.map(\.scope) == ["12 Oak", nil, nil, nil, nil]) // the deal is named once
    let (waves, _) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.map(\.count) == [1, 3, 1])

    let results = await engine.process(utterance: sentence)
    #expect(results.map(\.status) == [.executed, .executed, .executed, .executed, .confirmationRequired])
    #expect(results.map(\.waveIndex) == [0, 1, 1, 1, 2])
    #expect(board.open == "12 Oak")
    #expect(board.stage["12 Oak"] == "pending")
    #expect(board.earnest == ["12 Oak": 5000])
    #expect(board.closing == ["12 Oak": "June 6"])
    #expect(board.stage["48 Pine"] == "active") // no other deal was touched
    #expect(board.notified.isEmpty) // a message to other people waits for a hand

    let pending = try #require(engine.pipeline.pendingConfirmations.first)
    #expect(pending.targetScope == "12 Oak") // still the deal named in the first clause
    let sent = await engine.pipeline.confirmPending(pending.id)
    #expect(sent?.status == .executed)
    #expect(board.notified == ["12 Oak"])
}
