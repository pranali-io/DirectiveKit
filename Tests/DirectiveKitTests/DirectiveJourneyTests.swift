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
