<p align="center">
  <img src="assets/readme/mark.svg" alt="DirectiveKit icon" width="84" height="84">
</p>

<h1 align="center">DirectiveKit</h1>

<p align="center">
  A Swift SDK that turns speech into typed intents and runs them through a deterministic pipeline.
</p>

<p align="center">
  <img src="assets/readme/sentences.svg" width="560" alt="Three sentences spoken to a room with dimmable lights and blinds. “Lights to 20… no wait, 80”: the lights go straight to 80, and 20 is never applied. “Blinds to 0, lights to 30, then movie night”: blinds and lights move together, then the lights dim to 15. “Go back”: the lights return to 30.">
</p>

<p align="center">
  <sub>Swift 6 · iOS 18+ · macOS 14+ · no dependencies · part of <a href="https://pranali.io">Pranali</a></sub>
</p>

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

struct DimmerView: View {
    @State private var engine = DirectiveEngine(lexicons: [.universal, .smartHome])
    @State private var brightness: Double = 60

    var body: some View {
        VStack(spacing: 16) {
            Slider(value: $brightness, in: 0...100, step: 10)
                .directiveControl(
                    "lights.brightness",
                    title: "Brightness",
                    synonyms: ["dimmer"],
                    value: $brightness,
                    range: 0...100,
                    step: 10,
                    unit: "%"
                )
                .directiveScope("living_room")

            Button(engine.speech.isListening ? "Stop Listening" : "Push to Cue") {
                Task {
                    if engine.speech.isListening {
                        engine.speech.stop(commit: true)
                    } else if !(await engine.speech.start()) {
                        // Surface engine.speech.authorizationSummary to the user
                    }
                }
            }
        }
        .directiveEngine(engine)
    }
}
```

The host app needs `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription` in its `Info.plist` before `engine.speech.start()`.

Press **Push to Cue** and speak:

| Say | What happens |
| --- | --- |
| “Set brightness to 20… no wait, 80.” | Brightness goes straight to 80%. The 20 is never sent. |
| “Movie night.” | The smart-home lexicon maps the phrase to 15%. |
| “Go back.” | `DirectiveMemory` restores 80%. |

## Waves and lanes

<p align="center">
  <img src="assets/readme/waves.svg" width="560" alt="The sentence “on A1 ISO 2000 and on FX30 ISO 4000 and on A1 f/7.1” planned as two waves. Wave 1 sets ISO on both cameras at once. Wave 2 sets the A1 aperture, which waits because it shares the A1 lane.">
</p>

Commands for different hardware run together. Commands that share a lane, declared with `.serial(lane:)`, run one at a time in the order spoken. Above, the aperture change waits for the A1's lane without anyone saying “then”.

## Layers

| | Layer | Types |
| :-: | --- | --- |
| 3 | **Brain.** Turns a sentence into commands. Offline rules answer first; a model is asked only when the rules find nothing. | `DeterministicDirectiveBrain`<br>`AppleFoundationBrain` (on device, iOS and macOS 26+, no keys)<br>`OpenAIRealtimeBrain` (key kept in the Keychain) |
| 2 | **Lexicon.** Phrases that stand for commands. | `.universal`, `.setProduction`, `.smartHome`<br>`DirectiveHeuristicRule`, user aliases |
| 1 | **Pipeline.** What runs, in what order, and how to take it back. | `DirectiveRegistry`, `DirectivePipeline`<br>`DirectiveMemory`, `DirectiveBriefPlanner` |

## What it handles

- **SwiftUI modifiers.** `.directiveAction`, `.directiveTrigger`, `.directiveControl` and an ambient `.directiveScope`. Views register on appear and clean up on disappear.
- **Waves and lanes.** Independent targets run concurrently in a `TaskGroup`. `.serial(lane: "usb-cam-a1")` keeps one device's commands in order.
- **Corrections.** “f/2.8, no wait f/4” cancels the superseded value before it reaches hardware.
- **Memory.** Each action records its previous value, so “undo” and “go back to the previous aperture” work. Named marks restore a whole scene: “back to one”.
- **Safety tiers.** `.immediate`, `.confirm` and `.guarded`. A guarded action, such as stopping a live recording or unlocking a door, stays off for voice until the app opts in.
- **Brief mode.** Dictate several items at once. `DirectiveBriefPlanner` separates read-only checks from actions and returns a checklist you can run.
- **Offline first.** Apple's on-device `FoundationModels` and `Speech` by default: no API keys, works in Airplane Mode. `OpenAIRealtimeBrain` is optional; `DirectiveKeychainStore` keeps its key with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.

## License

MIT. See [LICENSE](LICENSE).

Built by [Pranali](https://pranali.io).
