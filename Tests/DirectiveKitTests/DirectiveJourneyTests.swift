import Observation
import os
import Testing
@testable import DirectiveKit

@MainActor
@Test func orderedJourneyStopsAtUnresolvedClauseAtEitherPace() async {
    for mode in ["", "ASAP, "] {
        let engine = DirectiveEngine(aliasPersistenceKey: nil)
        engine.commandJourneyEnabled = true
        var effects: [String] = []
        for (id, title) in [("app.first", "Open workspace"), ("app.last", "Export report")] {
            engine.registerNavigation(id: id, title: title) {
                effects.append(id)
                return DirectiveActionOutcome(spokenSummary: title)
            }
        }
        let results = await engine.process(utterance: mode + "Open workspace, then turn it into glitter, then export report")
        #expect(effects == ["app.first"])
        #expect(results.map(\.status) == [.executed, .notFound])
        #expect(engine.commandProgress?.totalSteps == 3)
        #expect(results.last?.spokenSummary.contains("glitter") == true)
    }
}

@MainActor
@Test func journeyStopsAtConfirmationAndValidatesOriginalContext() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.commandJourneyEnabled = true
    let scene = JourneyScene()
    var effects: [String] = []
    engine.commandContext = { scene.id }
    engine.registry.register(DirectiveActionDescriptor(id: "app.publish", title: "Publish report", safety: .confirm)) { _ in
        effects.append("publish")
        return DirectiveActionOutcome(spokenSummary: "Published")
    }
    engine.registerNavigation(id: "app.summary", title: "Show summary") {
        effects.append("summary")
        return DirectiveActionOutcome(spokenSummary: "Showing summary")
    }

    let results = await engine.process(utterance: "Quickly publish report, then show summary")
    #expect(results.map(\.status) == [.confirmationRequired])
    #expect(effects.isEmpty)
    scene.id = "two"
    await engine.confirmCommandStep()
    #expect(effects.isEmpty)
    #expect(engine.commandProgress?.results.map(\.status) == [.notFound])
}

@MainActor
@Test func numericCorrectionPreservesAnExplicitSequenceBoundary() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.commandJourneyEnabled = true
    var values: [DirectiveValue] = []
    engine.registry.register(.init(id: "app.iso", title: "ISO", parameter: .numeric(range: 100...6400))) { command in
        values.append(command.value)
        return .init(spokenSummary: "ISO updated")
    }

    let sequenced = await engine.process(utterance: "Fast, ISO 800, then actually 1600")
    #expect(sequenced.map(\.status) == [.executed, .notFound])
    #expect(values == [.number(800)])

    values = []
    let corrected = await engine.process(utterance: "Fast, ISO 800, actually 1600")
    #expect(corrected.map(\.status) == [.executed])
    #expect(values == [.number(1600)])
}

@MainActor
@Test func stopCommandCancelsAnInFlightConfirmation() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.commandJourneyEnabled = true
    var started = false
    var cancelled = false
    engine.registry.register(.init(id: "app.publish", title: "Publish report", safety: .confirm)) { _ in
        started = true
        do { try await Task.sleep(for: .seconds(1)) }
        catch { cancelled = true }
        return .init(succeeded: !cancelled, spokenSummary: cancelled ? "Stopped" : "Published")
    }

    let planned = await engine.process(utterance: "Publish report")
    #expect(planned.map(\.status) == [.confirmationRequired])
    let confirmation = Task { await engine.confirmCommandStep() }
    let deadline = ContinuousClock.now + .seconds(1)
    while !started && .now < deadline { await Task.yield() }
    engine.cancelCommand()
    await confirmation.value

    #expect(started)
    #expect(cancelled)
    #expect(!engine.commandBusy)
}

@MainActor
@Test func submittedCommandIsInFlightBeforeItStartsRunning() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    var effects: [String] = []
    engine.registerNavigation(id: "app.summary", title: "Show summary") {
        effects.append("summary")
        return DirectiveActionOutcome(spokenSummary: "Showing summary")
    }

    engine.submitCommand("Show summary")
    #expect(engine.commandInFlight)
    #expect(!engine.commandBusy)

    await waitUntilIdle(engine)
    #expect(effects == ["summary"])
    #expect(!engine.commandInFlight)
    #expect(!engine.commandBusy)
}

@MainActor
@Test func cancelledCommandIsNoLongerInFlight() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    var started = false
    var cancelled = false
    engine.registerNavigation(id: "app.summary", title: "Show summary") {
        DirectiveActionOutcome(spokenSummary: "Showing summary")
    }
    engine.registry.register(.init(id: "app.export", title: "Export report")) { _ in
        started = true
        do { try await Task.sleep(for: .seconds(1)) }
        catch { cancelled = true }
        return .init(succeeded: !cancelled, spokenSummary: cancelled ? "Stopped" : "Exported")
    }

    engine.submitCommand("Show summary")
    engine.cancelCommand()
    #expect(engine.commandInFlight)
    await waitUntilIdle(engine)
    #expect(!engine.commandInFlight)

    engine.submitCommand("Export report")
    let deadline = ContinuousClock.now + .seconds(1)
    while !started && .now < deadline { await Task.yield() }
    #expect(engine.commandInFlight)
    engine.cancelCommand()
    await waitUntilIdle(engine)
    #expect(cancelled)
    #expect(!engine.commandInFlight)
    #expect(!engine.commandBusy)
}

@MainActor
@Test func refusedSubmitNeverBecomesInFlight() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    let changed = ObservationFlag()
    withObservationTracking { _ = engine.commandInFlight } onChange: { changed.set() }

    engine.submitCommand("  \n")
    #expect(!engine.commandInFlight)
    await Task.yield()
    #expect(!engine.commandInFlight)
    #expect(!changed.value)
}

@MainActor
@Test func commandInFlightNotifiesObserversWhenItFlips() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.registerNavigation(id: "app.summary", title: "Show summary") {
        DirectiveActionOutcome(spokenSummary: "Showing summary")
    }

    let accepted = ObservationFlag()
    withObservationTracking { _ = engine.commandInFlight } onChange: { accepted.set() }
    engine.submitCommand("Show summary")
    #expect(accepted.value)

    let finished = ObservationFlag()
    withObservationTracking { _ = engine.commandInFlight } onChange: { finished.set() }
    await waitUntilIdle(engine)
    #expect(finished.value)
    #expect(!engine.commandInFlight)
}

@MainActor
private func waitUntilIdle(_ engine: DirectiveEngine) async {
    let deadline = ContinuousClock.now + .seconds(2)
    while engine.commandInFlight && .now < deadline { await Task.yield() }
}

@MainActor
@Test func spokenSubmissionPairsTheOriginalTextWithTheInitialRunOnly() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.commandJourneyEnabled = true
    engine.feedback.whisperEnabled = false
    engine.registry.register(.init(id: "app.publish", title: "Publish report", safety: .confirm)) { _ in
        .init(spokenSummary: "Published")
    }
    engine.registerNavigation(id: "app.export", title: "Export report") {
        .init(succeeded: false, spokenSummary: "Export failed")
    }
    var submissions: [String] = []
    var completions: [[DirectiveExecutionResult]] = []
    engine.onSpokenCommandSubmitted = { text in
        submissions.append(text)
        return { completions.append($0) }
    }
    engine.submitSpokenCommand("Turn it into glitter")
    engine.submitSpokenCommand("Export report")
    #expect(submissions == ["Turn it into glitter"])
    await waitUntilIdle(engine)
    #expect(completions.last?.last?.status == .notFound)

    engine.submitSpokenCommand("Export report")
    await waitUntilIdle(engine)
    #expect(completions.last?.last?.status == .failed)
    engine.submitSpokenCommand("What does warp drive mean?")
    #expect(completions.last?.last?.command.actionID == DirectiveKnowledgeCatalog.explainActionID)
    engine.submitSpokenCommand("Publish report")
    await waitUntilIdle(engine)
    #expect(completions.last?.last?.status == .confirmationRequired)
    await engine.confirmCommandStep()
    #expect(engine.commandProgress?.results.last?.status == .executed)
    #expect(submissions == ["Turn it into glitter", "Export report", "What does warp drive mean?", "Publish report"])
    #expect(completions.count == 4)
}

@MainActor
@Test func spokenCallbackIgnoresTypedPartialAndPreviouslySubmittedCommands() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    engine.commandJourneyEnabled = true
    engine.submitSpokenCommand("Earlier command")
    var submissions: [String] = []
    var completed: [String] = []
    engine.onSpokenCommandSubmitted = { text in
        submissions.append(text)
        return { _ in completed.append(text) }
    }
    await waitUntilIdle(engine)
    engine.submitCommand("Typed command")
    await waitUntilIdle(engine)
    await engine.process(utterance: "Direct call")
    engine.speech.onPartialUtterance?("Incomplete")
    #expect(submissions.isEmpty)
    engine.speech.onFinalUtterance?("Final speech")
    #expect(submissions == ["Final speech"])
    let deadline = ContinuousClock.now + .seconds(2)
    while completed.isEmpty && .now < deadline { await Task.yield() }
    #expect(completed == ["Final speech"])
}

private final class ObservationFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}

@MainActor
@Test func journeyUsesIndividualClausesAndDoesNotSkipNegativeOrFailedSteps() async {
    let engine = DirectiveEngine(aliasPersistenceKey: nil)
    engine.commandJourneyEnabled = true
    var utterances: [String] = []
    engine.registry.register(.init(id: "app.effect", title: "Turn effect on", parameter: .toggle)) { command in
        utterances.append(command.utterance)
        return .init(spokenSummary: "Applied")
    }
    engine.registry.register(.init(id: "app.export", title: "Export report")) { command in
        utterances.append(command.utterance)
        return .init(succeeded: false, spokenSummary: "Disk is full")
    }
    let results = await engine.process(utterance: "ASAP: turn effect on, then export report, then turn effect off")
    #expect(utterances == ["effect on", "export report"])
    #expect(results.map(\.status) == [.executed, .failed])
    utterances = []
    let negative = await engine.process(utterance: "Do not export report, then turn effect on")
    #expect(utterances.isEmpty)
    #expect(negative.map(\.status) == [.notFound])
}

@Test func explicitPaceOnlyChangesPresentation() {
    #expect(DirectiveJourneyRequest("Fast, open settings").utterance == "open settings")
    #expect(DirectiveJourneyRequest("Show urgent deals").pace == .guided)
    #expect(DirectiveJourneyRequest("Set shutter fast").pace == .guided)
    #expect(DirectiveJourneyRequest("Open settings right now").pace == .immediate)
}

@MainActor
@Test func effectAwareJourneyPausesAfterDisplayAndFastSkipsThePause() async {
    let registry = DirectiveRegistry()
    let pipeline = DirectivePipeline(registry: registry, memory: DirectiveMemory())
    let pause: Duration = .milliseconds(70)
    var times: [ContinuousClock.Instant] = []

    for (id, presentation) in [("change", DirectiveActionPresentation.change), ("show", .display), ("finish", .change)] {
        registry.register(.init(id: id, presentation: presentation)) { _ in
            times.append(.now)
            return .init(spokenSummary: id)
        }
    }
    let plan = DirectivePlan(utterance: "change then show then finish",
                             commands: ["change", "show", "finish"].map { DirectiveCommand(actionID: $0) },
                             brainSource: "test")
    let guided = await pipeline.executeJourney(plan, guidedStepDelay: pause, effectAwarePacing: true)
    #expect(guided.map(\.status) == [.executed, .executed, .executed])
    try? #require(times.count == 3)
    guard times.count == 3 else { return }
    #expect(times[1].duration(to: times[2]) >= pause)

    times = []
    let fast = await pipeline.executeJourney(plan, pace: .immediate, guidedStepDelay: .seconds(3), effectAwarePacing: true)
    #expect(fast.map(\.status) == [.executed, .executed, .executed])
    guard times.count == 3 else { return }
    #expect(times[1].duration(to: times[2]) < .seconds(2))
}

@MainActor private final class JourneyScene {
    var id = "one"
}
