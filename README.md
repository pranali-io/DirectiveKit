<p align="center">
  <img src="assets/readme/mark.svg" alt="DirectiveKit icon" width="84" height="84">
</p>

<h1 align="center">DirectiveKit</h1>

<p align="center">
  A Swift SDK. Your views register the controls they own; one spoken sentence becomes typed commands for them.
</p>

<p align="center">
  <img src="assets/readme/apps.svg" width="560" alt="Three apps answer spoken sentences on their own screens. A forecast’s region, week and measure change together. A phone opens the next patient’s chart, then her A1c trend. A deal moves to pending with its inspection booked, and a message to the buyers waits for a finger to press Send. The sentences are in the table below.">
</p>

<p align="center">
  <sub>v0.1 · Swift 6 · iOS 18+ · macOS 14+ · no dependencies · part of <a href="https://pranali.io">Pranali</a></sub>
</p>

DirectiveKit adds no chat pane and holds no conversation. The answer to a sentence is the app's own screen changing; a short spoken confirmation is on by default and can be turned off. One sentence can stand for several presses, and the speaker does not have to find each control first.

| Say | What the app does |
| --- | --- |
| “West, week 37… no wait, 38, by amount.” | Sets region, week and measure in one wave. The 37 is dropped before any handler runs. |
| “Pin it to the board.” “Undo that.” | Undo takes back the pin and leaves the three filters. |
| “Next patient, then her A1c trend.” | Two commands in order: the trend waits for the chart. Each handler does its own navigating. Both are read-only checks, so nothing is recorded for undo. |
| “12 Oak to pending, inspection Fri at ten.” | Moves the deal and books the inspection in one wave. The second clause keeps the deal named in the first. |
| “Notify the buyers.” | Still 12 Oak, the deal in focus. A `.confirm` action: the result is `.confirmationRequired` and its handler does not run until the app calls `confirmPending`. |

[`ReadmeFigureTests.swift`](Tests/DirectiveKitTests/ReadmeFigureTests.swift) runs each sentence through the offline rules brain and the pipeline, against plain registered handlers. It checks the plan, the waves and the state afterwards. It does not drive a screen: what a handler shows is the app's own code.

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
- `spokenSummary` is the short confirmation the engine can speak back. Set `engine.feedback.whisperEnabled = false` for silence.
- `engine.process(utterance:)` takes any `String`: typed text, your own speech-to-text and tests use the same path as the microphone.
- The modifiers are SwiftUI. `DirectiveRegistry` and `DirectivePipeline` underneath are plain `@MainActor` classes you can call from UIKit or AppKit.
- A view registers its controls when it appears and removes them when it goes. To let a sentence reach a screen that is not open, register that action on a view that stays mounted, such as the root, and navigate in its handler.

## Waves and lanes

<p align="center">
  <img src="assets/readme/waves.svg" width="560" alt="The sentence “on A1 ISO 2000 and on FX30 ISO 4000 and on A1 f/7.1” planned as two waves. Wave 1 sets ISO on both cameras at once. Wave 2 sets the A1 aperture, which waits because it shares the A1 lane.">
</p>

Commands on independent targets run in the same wave. Handlers run on the main actor, so within a wave they interleave at their `await`s; they do not run on separate threads. Commands that share a lane, declared with `.serial(lane:)`, run one at a time in the order spoken. Above, the aperture change waits for the A1's lane without anyone saying “then”.

## Layers

| | Layer | Types |
| :-: | --- | --- |
| 3 | **Brain.** Turns a sentence into commands. Offline rules answer first. A model is asked only when the rules find no command at all; a partly matched sentence runs as matched. | `DeterministicDirectiveBrain`<br>`AppleFoundationBrain` (on device, iOS and macOS 26+, no keys)<br>`OpenAIRealtimeBrain` (key kept in the Keychain) |
| 2 | **Lexicon.** Phrases that stand for commands: the built-in sets, your product's own, and aliases a user adds. | `.universal`, `.setProduction`, `.smartHome`<br>`DirectiveLexicon`, `DirectiveHeuristicRule` |
| 1 | **Pipeline.** What runs, in what order, and how to take it back. | `DirectiveRegistry`, `DirectivePipeline`<br>`DirectiveMemory`, `DirectiveBriefPlanner` |

## What it handles

- **SwiftUI modifiers.** `.directiveAction`, `.directiveTrigger`, `.directiveControl` and an ambient `.directiveScope`. Views register on appear and clean up on disappear.
- **Waves and lanes.** Independent targets share a wave. `.serial(lane: "usb-cam-a1")` keeps one device's commands in order, and “then” makes a step wait for the one before it.
- **Scopes.** Name a target once (“on A1”, “12 Oak to…”) and the clauses after it keep that target. A command given a scope never falls back to a different one: if that target lacks the control, the result is `.notFound`. A command with no scope goes to the scope in focus, then to a control registered without one.
- **Corrections.** “f/2.8, no wait f/4” drops the superseded value before any handler runs.
- **Memory.** A change is recorded with its previous value, so “undo” takes back the last one: one action, not the whole wave. “Go back to the previous aperture” takes back that control's last change. Named marks restore a whole scene: “back to one”.
- **Safety tiers.** `.immediate`, `.confirm` and `.guarded`. A confirm action waits in `pendingConfirmations` until the app calls `confirmPending`. A guarded action, such as stopping a live recording or unlocking a door, returns `.blockedBySafety` until the app opts in with `registry.setGuard`.
- **Read-only checks.** An action marked `isReadOnlyCheck` looks something up or opens a screen. It leaves no undo record. `engine.dictateBrief(_:)` takes several dictated items and returns a `DirectiveBrief` with its `checks` and `actions` apart; `engine.briefPlanner.runActiveBrief()` runs it.
- **Offline first.** The rules brain needs no network and no key. On iOS and macOS 26+, `AppleFoundationBrain` adds an on-device model for sentences the rules miss. Speech uses Apple's recognizer: on the device when it supports the language (`preferOnDevice`, on by default), through Apple's servers otherwise. `OpenAIRealtimeBrain` is optional; `DirectiveKeychainStore` keeps its key with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.

## License

MIT. See [LICENSE](LICENSE).

Built by [Pranali](https://pranali.io).
