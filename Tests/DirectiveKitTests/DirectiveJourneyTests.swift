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

@MainActor private final class JourneyScene {
    var id = "one"
}
