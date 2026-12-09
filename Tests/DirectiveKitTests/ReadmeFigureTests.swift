import Foundation
import Testing
@testable import DirectiveKit

// The README's first figure draws three apps answering sentences. Each sentence is run here,
// through the offline rules brain, against controls registered the way those apps would
// register them. If a test here changes, the figure in docs/diagrams/apps.mjs changes with it.

// MARK: - A forecast on a tablet

@MainActor private final class ForecastScreen {
    var region = "All"
    var week = 41
    var measure = "count"
    var pinned = false
    var weeksApplied: [Int] = []

    /// Layer 2: what this team says. "West" alone means the region; "by amount" means the measure.
    static let lexicon = DirectiveLexicon(name: "Forecast", rules: [
        DirectiveHeuristicRule(phrase: "west", actionID: "forecast.region", value: .text("West")),
        DirectiveHeuristicRule(phrase: "by amount", actionID: "forecast.measure", value: .text("amount")),
    ])

    func register(in engine: DirectiveEngine) {
        engine.registry.register(
            DirectiveActionDescriptor(id: "forecast.region", parameter: .discrete(choices: ["All", "West", "East"])),
            currentValue: { .text(self.region) }
        ) { inv in
            let prev = self.region
            if let s = inv.value.asString { self.region = s }
            return DirectiveActionOutcome(spokenSummary: self.region, previousValue: .text(prev), appliedValue: .text(self.region))
        }
        engine.registry.register(
            DirectiveActionDescriptor(id: "forecast.week", parameter: .numeric(range: 1...52)),
            currentValue: { .number(Double(self.week)) }
        ) { inv in
            let prev = self.week
            if let n = inv.value.asInt { self.week = n; self.weeksApplied.append(n) }
            return DirectiveActionOutcome(spokenSummary: "Week \(self.week)", previousValue: .number(Double(prev)), appliedValue: .number(Double(self.week)))
        }
        engine.registry.register(
            DirectiveActionDescriptor(id: "forecast.measure", parameter: .discrete(choices: ["count", "amount"])),
            currentValue: { .text(self.measure) }
        ) { inv in
            let prev = self.measure
            if let s = inv.value.asString { self.measure = s }
            return DirectiveActionOutcome(spokenSummary: "By \(self.measure)", previousValue: .text(prev), appliedValue: .text(self.measure))
        }
        engine.registry.register(
            DirectiveActionDescriptor(id: "forecast.pin", parameter: .toggle),
            currentValue: { .bool(self.pinned) }
        ) { inv in
            let prev = self.pinned
            if let b = inv.value.asBool { self.pinned = b }
            return DirectiveActionOutcome(spokenSummary: self.pinned ? "Pinned" : "Unpinned", previousValue: .bool(prev), appliedValue: .bool(self.pinned))
        }
    }
}

@Test @MainActor func forecastSentenceSetsThreeControlsInOneWaveAndDropsTheCorrectedWeek() async throws {
    let engine = DirectiveEngine(lexicons: [.universal, ForecastScreen.lexicon], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let screen = ForecastScreen()
    screen.register(in: engine)

    let sentence = "West, week 37… no wait, 38, by amount"
    let plan = try await engine.hybridBrain.interpret(utterance: sentence, registry: engine.registry, memory: engine.memory)
    #expect(plan.brainSource == "Deterministic")
    #expect(plan.commands.map(\.actionID) == ["forecast.region", "forecast.week", "forecast.measure"])
    #expect(!plan.commands.contains { $0.value == .number(37) }) // the corrected value is gone before anything runs
    let (waves, superseded) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.count == 1)
    #expect(waves[0].count == 3)
    #expect(superseded.isEmpty)

    let results = await engine.process(utterance: sentence)
    #expect(results.count == 3)
    #expect(results.allSatisfy { $0.status == .executed && $0.waveIndex == 0 })
    #expect(screen.region == "West")
    #expect(screen.week == 38)
    #expect(screen.weeksApplied == [38])
    #expect(screen.measure == "amount")

    let pin = await engine.process(utterance: "pin it to the board")
    #expect(pin.map(\.status) == [.executed])
    #expect(screen.pinned)

    // Undo takes back the last change only: the pin goes, the three filters stay.
    let undo = await engine.process(utterance: "undo that")
    #expect(undo.map(\.status) == [.executed])
    #expect(!screen.pinned)
    #expect(screen.region == "West")
    #expect(screen.week == 38)
    #expect(screen.measure == "amount")
}

// MARK: - A chart on a phone

@MainActor private final class ClinicApp {
    let queue = ["Chen", "Okafor"]
    var open: String?
    var trend: String?

    func register(in engine: DirectiveEngine) {
        engine.registry.register(
            DirectiveActionDescriptor(id: "schedule.next_patient", isReadOnlyCheck: true)
        ) { _ in
            let next = self.open.flatMap { self.queue.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            guard next < self.queue.count else { return DirectiveActionOutcome(succeeded: false, spokenSummary: "No one waiting") }
            self.open = self.queue[next]
            self.trend = nil
            return DirectiveActionOutcome(spokenSummary: self.queue[next])
        }
        engine.registry.register(
            DirectiveActionDescriptor(id: "chart.trend", parameter: .discrete(choices: ["A1c", "LDL", "TSH", "eGFR"]), isReadOnlyCheck: true)
        ) { inv in
            // "her" is whoever the step before opened; without a chart open there is nothing to show.
            guard let patient = self.open, let lab = inv.value.asString else {
                return DirectiveActionOutcome(succeeded: false, spokenSummary: "No chart open")
            }
            self.trend = "\(patient) \(lab)"
            return DirectiveActionOutcome(spokenSummary: "\(lab) trend")
        }
    }
}

@Test @MainActor func chartSentenceOpensThePatientThenTheTrendAndRecordsNothingToUndo() async throws {
    let engine = DirectiveEngine(lexicons: [.universal], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let app = ClinicApp()
    app.register(in: engine)

    let sentence = "next patient, then her A1c trend"
    let plan = try await engine.hybridBrain.interpret(utterance: sentence, registry: engine.registry, memory: engine.memory)
    #expect(plan.commands.map(\.actionID) == ["schedule.next_patient", "chart.trend"])
    #expect(plan.commands[1].value == .text("A1c"))
    let (waves, _) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.map(\.count) == [1, 1]) // "then": the trend waits for the chart

    let results = await engine.process(utterance: sentence)
    #expect(results.map(\.status) == [.executed, .executed])
    #expect(results.map(\.waveIndex) == [0, 1])
    #expect(app.open == "Chen")
    #expect(app.trend == "Chen A1c")

    // Both are read-only checks, so there is no change for "undo that" to take back.
    let undo = await engine.process(utterance: "undo that")
    #expect(undo.map(\.status) == [.notFound])
    #expect(app.trend == "Chen A1c")
}

// MARK: - Deals on a phone

@MainActor private final class DealBoard {
    var stage: [String: String] = ["48 Pine": "active", "12 Oak": "active", "7 Birch": "active", "3 Elm": "pending"]
    var inspection: [String: String] = [:]
    var notified: [String] = []

    /// Layer 2: a stage said on its own moves the deal in scope to that stage.
    static let lexicon = DirectiveLexicon(name: "Deals", rules: ["active", "pending", "closed"].map {
        DirectiveHeuristicRule(phrase: $0, actionID: "deal.stage", value: .text($0))
    })

    func register(in engine: DirectiveEngine) {
        for deal in stage.keys.sorted() {
            engine.registry.register(
                DirectiveActionDescriptor(id: "deal.stage", scope: deal, parameter: .discrete(choices: ["active", "pending", "closed"])),
                currentValue: { .text(self.stage[deal] ?? "") }
            ) { inv in
                let prev = self.stage[deal] ?? ""
                if let s = inv.value.asString { self.stage[deal] = s }
                engine.registry.setFocusScope(deal) // the deal just moved is the one on screen
                return DirectiveActionOutcome(spokenSummary: "\(deal) \(self.stage[deal] ?? "")", previousValue: .text(prev), appliedValue: inv.value)
            }
            engine.registry.register(
                DirectiveActionDescriptor(id: "deal.inspection", scope: deal, parameter: .text()),
                currentValue: { .text(self.inspection[deal] ?? "") }
            ) { inv in
                let prev = self.inspection[deal] ?? ""
                let slot = (inv.value.asString ?? "").replacingOccurrences(of: "inspection ", with: "")
                self.inspection[deal] = slot
                return DirectiveActionOutcome(spokenSummary: "Inspection \(slot)", previousValue: .text(prev), appliedValue: .text(slot))
            }
            engine.registry.register(
                DirectiveActionDescriptor(id: "deal.notify_buyers", scope: deal, synonyms: ["notify the buyers", "notify"], safety: .confirm)
            ) { _ in
                self.notified.append(deal)
                return DirectiveActionOutcome(spokenSummary: "Sent to buyers")
            }
        }
    }
}

@Test @MainActor func dealSentenceMovesTheStageAndBooksTheInspectionTogetherThenWaitsToSend() async throws {
    let engine = DirectiveEngine(lexicons: [.universal, DealBoard.lexicon], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let board = DealBoard()
    board.register(in: engine)

    let sentence = "12 Oak to pending, inspection Fri at ten"
    let plan = try await engine.hybridBrain.interpret(utterance: sentence, registry: engine.registry, memory: engine.memory)
    #expect(plan.commands.map(\.actionID) == ["deal.stage", "deal.inspection"])
    #expect(plan.commands.allSatisfy { $0.scope == "12 Oak" }) // the second clause keeps the deal named in the first
    let (waves, _) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.map(\.count) == [2])

    let results = await engine.process(utterance: sentence)
    #expect(results.allSatisfy { $0.status == .executed && $0.waveIndex == 0 })
    #expect(board.stage["12 Oak"] == "pending")
    #expect(board.inspection["12 Oak"] == "fri at ten")
    #expect(board.stage["48 Pine"] == "active")
    #expect(board.inspection.count == 1)

    // A message to other people is a .confirm action: the sentence prepares it, a hand sends it.
    let held = await engine.process(utterance: "notify the buyers")
    #expect(held.map(\.status) == [.confirmationRequired])
    #expect(board.notified.isEmpty)
    let pending = try #require(engine.pipeline.pendingConfirmations.first)
    #expect(pending.targetScope == "12 Oak")

    let sent = await engine.pipeline.confirmPending(pending.id)
    #expect(sent?.status == .executed)
    #expect(board.notified == ["12 Oak"])
}
