import SwiftUI
import Testing
import DirectiveKit

// The code under "Use" in README.md, kept here so it is compiled and run with the tests.
// Change the two together.

extension DirectiveLexicon {
    /// What this team says. "West" on its own means the region.
    static let forecast = DirectiveLexicon(name: "Forecast", rules: [
        DirectiveHeuristicRule(phrase: "west", actionID: "forecast.region", value: .text("West")),
    ])
}

struct ForecastView: View {
    @State private var engine = DirectiveEngine(lexicons: [.universal, .forecast])
    @State private var region = "All"
    @State private var week = 41.0

    var body: some View {
        VStack(spacing: 16) {
            Picker("Region", selection: $region) {
                ForEach(["All", "West", "East"], id: \.self) { Text($0) }
            }
            .directiveAction(
                "forecast.region",
                parameter: .discrete(choices: ["All", "West", "East"]),
                currentValue: { .text(region) }
            ) { spoken in
                let previous = region
                region = spoken.value.asString ?? region
                return DirectiveActionOutcome(spokenSummary: region, previousValue: .text(previous), appliedValue: .text(region))
            }

            Slider(value: $week, in: 1...52, step: 1)
                .directiveControl("forecast.week", value: $week, range: 1...52)

            Button(engine.speech.isListening ? "Stop" : "Speak") {
                Task {
                    if engine.speech.isListening {
                        engine.speech.stop(commit: true)
                    } else if !(await engine.speech.start()) {
                        // Show engine.speech.authorizationSummary
                    }
                }
            }
        }
        .directiveEngine(engine)
    }
}

/// The sentences the README says to try, against the same two registrations the view makes.
@Test @MainActor func readmeExampleSentenceSetsRegionAndWeekTogetherAndUndoRestoresTheWeek() async {
    let engine = DirectiveEngine(lexicons: [.universal, .forecast], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    var region = "All"
    var week = 41.0
    var weeksSet: [Double] = []
    engine.registry.register(
        DirectiveActionDescriptor(id: "forecast.region", parameter: .discrete(choices: ["All", "West", "East"])),
        currentValue: { .text(region) }
    ) { spoken in
        let previous = region
        region = spoken.value.asString ?? region
        return DirectiveActionOutcome(spokenSummary: region, previousValue: .text(previous), appliedValue: .text(region))
    }
    engine.registry.register(
        DirectiveActionDescriptor(id: "forecast.week", parameter: .numeric(range: 1...52)),
        currentValue: { .number(week) }
    ) { spoken in
        let previous = week
        if let n = spoken.value.asDouble { week = n; weeksSet.append(n) }
        return DirectiveActionOutcome(spokenSummary: "Week", previousValue: .number(previous), appliedValue: .number(week))
    }

    let results = await engine.process(utterance: "West, week 37… no wait, 38")
    #expect(results.map(\.waveIndex) == [0, 0])
    #expect(region == "West")
    #expect(weeksSet == [38])

    await engine.process(utterance: "week 30")
    #expect(week == 30)
    await engine.process(utterance: "undo that")
    #expect(week == 38)
    #expect(region == "West")
}
