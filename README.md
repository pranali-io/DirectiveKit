<p align="center">
  <img src="assets/readme/mark.svg" alt="DirectiveKit icon" width="84" height="84">
</p>

<h1 align="center">DirectiveKit</h1>

<p align="center">
  A Swift SDK. Your app registers its controls, from SwiftUI views or from its own store; one spoken sentence becomes typed commands for them.
</p>

<p align="center">
  <img src="assets/readme/apps.svg" width="560" alt="Two phone apps each carry out one long spoken sentence on their own screens. A forecast opens, three of its controls change in one wave, and the app saves it as Plan B. A patient’s chart opens, then its orders; two orders and a switch are set in one wave, and the request to sign is refused. The sentences are in the table below.">
</p>

<p align="center">
  <sub>v0.1 · Swift 6 · iOS 18+ · macOS 14+ · no dependencies · part of <a href="https://pranali.io">Pranali</a></sub>
</p>

DirectiveKit adds no chat pane and holds no conversation. A sentence runs your own handlers, so the answer is the app's own screen changing; a short spoken readout of what was done is on by default and can be turned off. When the controls are registered ahead of the screens that show them, one sentence can cross several screens and stand for several presses, and the speaker does not have to find each control first.

| Say | What the app does |
| --- | --- |
| “Open the West forecast, then week 38, by amount, growth up 2, then save as Plan B.” | Three waves: the opening clause, then one more at each “then”. The first opens the forecast. The second sets the week, sets the measure (“by amount” is a rule in the app's own lexicon) and steps growth from 4% to 6%: “up 2” arrives as `.delta(2)`, not as a number to set. The third saves: a text control is handed its clause, `save as plan b`, and the app takes the name from it. |
| “Next patient, then orders, then A1c, lipids, fasting, then sign.” | Four waves across three screens. A wave starts after the one before it has finished, so Orders opens after the chart, and the three order handlers find Orders open. Sign is `.guarded`, and a guarded action is refused until the app enables it: the result is `.blockedBySafety`, its handler does not run and the orders stay unsigned. After `registry.setGuard("clinic.voice_sign", enabled: true)`, saying “sign” again signs. |

In the figure, the island at the top of each phone shows the app listening, then one dash for each wave; the dash of a refused wave is crossed. A clause is underlined once it has been understood and, where it names a row on screen, that row is marked, while the sentence is still being said: `engine.speech.onPartialUtterance` hands the app the words so far, and the app can pass them to `engine.hybridBrain.interpret` to read a plan, which runs nothing; matching that plan's commands back to the words is the app's own work. Handlers run only when the complete sentence is processed. The island and the marks are these apps' own drawing, not something the SDK renders.

[`ReadmeFigureTests.swift`](Tests/DirectiveKitTests/ReadmeFigureTests.swift) runs both sentences through the offline rules brain and the pipeline, against plain registered handlers and the forecast's small lexicon. The tests assert command ids, wave grouping, result statuses and the state afterwards; the forecast test also reads plans from two parts of its sentence and counts that no handler ran. Each app in them registers its controls from a store before any sentence is planned, which is what lets a clause name a control whose screen is not open yet; the earlier handlers open the forecast or the chart, and the later ones use that state. The tests do not drive a screen or the microphone. A third test in the file does the same for a sentence that names a target once and ends in a `.confirm` action.

## Install

```swift
dependencies: [
    .package(url: "https://github.com/pranali-io/DirectiveKit.git", from: "0.1.0")
]
```

Add `"DirectiveKit"` to your target's dependencies. In Xcode: **File → Add Package Dependencies…** and paste the URL.

## Use

```swift
import SwiftUI
import DirectiveKit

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
```

The host app needs `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription` in its `Info.plist` before `engine.speech.start()`.

Press **Speak** and say “West, week 37… no wait, 38.” The picker and the slider change in the same wave, and the slider is set once, to 38. Say “week 30”, then “undo that”, and the week returns to 38.

- A control answers to its title, the last part of its id, or a synonym, so `forecast.week` hears “week”. A lexicon rule covers what people say instead, such as “West” on its own.
- `spokenSummary` is the short readout the engine can speak back. Set `engine.feedback.whisperEnabled = false` for silence.
- `engine.process(utterance:)` takes any `String`: typed text, your own speech-to-text and tests use the same path as the microphone.
- The modifiers are SwiftUI. `DirectiveRegistry` and `DirectivePipeline` underneath are plain `@MainActor` classes you can call from UIKit or AppKit.
- A view registers its controls when it appears and removes them when it goes. To let a sentence reach a screen that is not open, register the action where it outlives that screen: on a view that stays mounted, or from your own store with `engine.registry.register`. Its handler changes your state; your navigation follows.

## Ordered voice commands

Use `DirectiveCommandButton(engine:suggestion:showSuggestionInToolbar:)` in a SwiftUI toolbar to offer an editable example, typed input, and tap-to-speak with an explicit finish. The toolbar requires on-device speech and keeps typed input available. Register actions and navigation against the scene's existing state. Use a different engine for each independently controlled scene. `commandContext` can identify the active document or device so a run and its pending confirmation will stop if that target changes.

The command button uses the deterministic ordered journey. A supported prefix can complete. An unknown clause, failed or clamped action, or required confirmation stops subsequent work and leaves a report. Confirm applies only to that step. A new request can pick up the remaining work. In ordinary mode a short pause separates steps. “ASAP” or “right now” skips the pause and retains the same checks. Set `engine.commandJourneyEnabled = true` if existing callers of `process(utterance:)` should also use the ordered journey. The wave pipeline remains available through `DirectivePipeline.execute(_:)`.

For navigation, register stable routes with `engine.registerNavigation`. For a native file picker or other interactive system handoff, let the app own presentation and stop if it needs user input. Use the same authorized service handlers if the app exposes an App Intent or Shortcuts action. macOS sandboxed apps need the audio input entitlement. Apps that manage a shared iOS audio session can set `engine.speech.managesAudioSession = false` and provide the active input route themselves.

## Waves and lanes

<p align="center">
  <img src="assets/readme/waves.svg" width="560" alt="The sentence “on A1 ISO 2000 and on FX30 ISO 4000 and on A1 f/7.1” planned as two waves. Both ISO commands are scheduled in wave 1. Wave 2 sets the A1 aperture, which waits because it shares the A1 lane.">
</p>

Commands that nothing orders, neither a “then” nor a shared lane, are scheduled in the same wave. Handlers run on the main actor, so within a wave they interleave only where they `await`; they do not run on separate threads. Commands that share a lane, declared with `.serial(lane:)`, run one at a time in the order spoken. Above, the aperture change waits for the A1's lane without anyone saying “then”.

## Layers

| | Layer | Types |
| :-: | --- | --- |
| 3 | **Brain.** Turns a sentence into commands. Offline rules answer first. If they return any command, that plan is kept; only an empty plan falls back to a model, when one is configured. | `DeterministicDirectiveBrain`<br>`AppleFoundationBrain` (on device, iOS and macOS 26+, no keys)<br>`OpenAIRealtimeBrain` (key kept in the Keychain) |
| 2 | **Lexicon.** Phrases that stand for commands: the built-in sets, your product's own, and aliases a user adds. | `.universal`, `.setProduction`, `.smartHome`<br>`DirectiveLexicon`, `DirectiveHeuristicRule` |
| 1 | **Pipeline.** What runs, in what order, and how to take it back. | `DirectiveRegistry`, `DirectivePipeline`<br>`DirectiveMemory`, `DirectiveBriefPlanner` |

## What it handles

- **SwiftUI modifiers.** `.directiveAction`, `.directiveTrigger`, `.directiveControl` and an ambient `.directiveScope`. Views register on appear and clean up on disappear, so a control registered by a view can be named only while that view is mounted.
- **Waves and lanes.** Commands that nothing orders share a wave. `.serial(lane: "usb-cam-a1")` keeps one device's commands in order, and “then” makes a step wait for the wave before it.
- **Scopes.** Two things carry a target. Within one stretch of a sentence, a target said once (“on A1, ISO 2000, f/4”) is kept by the clauses after it, until another target or a “then”. Across a “then”, a command with no scope resolves to the scope in focus (`registry.setFocusScope`), then to a control registered without a scope, then to the only registration of that action if there is just one. A command given a scope never lands on a different one: if that target lacks the control, the result is `.notFound`.
- **Corrections.** “f/2.8, no wait f/4” drops the superseded value before any handler runs.
- **Memory.** A change is recorded when its previous value is known, returned by the handler or read from the control's `currentValue`, so “undo” takes back the last recorded change: one action, not the whole wave. “Go back to the previous aperture” takes back that control's last change. A named mark saves the controls that report a current value and puts them back, through the same safety tiers: “back to one”.
- **Safety tiers.** `.immediate`, `.confirm` and `.guarded`. A confirm action waits in `pendingConfirmations` until the app calls `confirmPending`. A guarded action, such as stopping a live recording or unlocking a door, is refused until the app enables it: it returns `.blockedBySafety` and skips its handler. After `registry.setGuard(_:enabled: true)`, later requests run.
- **Read-only checks.** Mark a lookup or a navigation `isReadOnlyCheck` to keep it out of the undo history. The flag is a label; it does not stop a handler from changing state.
- **Briefs.** `engine.dictateBrief(_:)` takes several dictated items and returns a `DirectiveBrief` with its `checks` and its `actions` apart; `engine.briefPlanner.runActiveBrief()` runs the checks, then the actions.
- **Offline first.** The rules brain needs no network and no key. On iOS and macOS 26+, `AppleFoundationBrain` can use the on-device model, when it is available, for sentences the rules return nothing for. Speech uses Apple's recognizer: it is asked to stay on the device when it supports that for the language (`preferOnDevice`, on by default); otherwise where the audio goes is the recognizer's choice. `OpenAIRealtimeBrain` is optional; `DirectiveKeychainStore` keeps its key with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.

## License

MIT. See [LICENSE](LICENSE).

Built by [Pranali](https://pranali.io).
