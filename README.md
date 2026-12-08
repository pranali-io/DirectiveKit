<p align="left">
  <img src="assets/directivekit-icon.svg" alt="DirectiveKit icon" width="72" height="72" />
</p>

# DirectiveKit

**Real-time voice commands and action pipelining for SwiftUI apps and connected Apple-ecosystem hardware.**

Drop one modifier onto any SwiftUI view—or register any hardware controller—and your app responds to fast, natural, chained, and mid-sentence-corrected speech with deterministic undo memory, parallel/sequential dependency planning, and pluggable on-device (`FoundationModels`) or cloud (`OpenAI Realtime`) reasoning.

Zero third-party dependencies · Swift 6 strict concurrency · iOS 18+ · macOS 14+ · Part of [Pranali](https://pranali.io)

---

## Installation (Swift Package Manager)

Add DirectiveKit to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/pranali-io/DirectiveKit.git", from: "0.1.0")
]
```

Then add `"DirectiveKit"` to your target's dependencies, or in Xcode choose **File → Add Package Dependencies…** and enter `https://github.com/pranali-io/DirectiveKit.git`.

---

## Quick Start (3 Lines in SwiftUI)

```swift
import SwiftUI
import DirectiveKit

struct DimmerView: View {
    @State private var engine = DirectiveEngine(lexicons: [.universal, .smartHome])
    @State private var brightness: Double = 60

    var body: some View {
        VStack(spacing: 16) {
            Slider(value: $brightness, in: 0...100, step: 10)
                .directiveControl("lights.brightness", title: "Brightness", synonyms: ["dimmer"], value: $brightness, range: 0...100, step: 10, unit: "%")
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

> **Host App Permissions:** Add `NSMicrophoneUsageDescription` and `NSSpeechRecognitionUsageDescription` to your host app's `Info.plist` before calling `engine.speech.start()`.

Now press **Push to Cue** and speak:
- *"Set brightness to 20… no wait, 80."* → mid-sentence override skips `20` and jumps straight to `80%`.
- *"Movie night."* → Layer 2 lexicon maps directly to `15%`.
- *"Go back to the previous setting."* → `DirectiveMemory` restores `80%`.

---

## Three-Layer Architecture

```
Spoken Utterance (AirPods / Mic / Brief Dictation)
        │
        ▼
┌──────────────────────────────────────────────────────────┐
│ Layer 3 · Pluggable Brains (DirectiveBrain)                 │
│  • AppleFoundationBrain (iOS/macOS 26+ offline, 0 keys)  │
│  • OpenAIRealtimeBrain  (wss://.../realtime via Keychain)│
│  • DeterministicDirectiveBrain (offline <1 ms fallback)     │
└──────────────────────────────────────────────────────────┘
        │
        ▼
┌──────────────────────────────────────────────────────────┐
│ Layer 2 · Domain Lexicons & User Heuristics              │
│  • Built-in presets (.universal, .setProduction,         │
│    .smartHome) + custom DirectiveHeuristicRule + user aliases│
└──────────────────────────────────────────────────────────┘
        │
        ▼
┌──────────────────────────────────────────────────────────┐
│ Layer 1 · Canonical Capability Graph & Pipeline          │
│  • DirectiveRegistry (.directiveAction / .directiveControl)       │
│  • DirectivePipeline (parallel waves + serial hardware lanes│
│    + mid-speech coalescing + safety tier guards)         │
│  • DirectiveMemory (per-action undo + "back to one" marks)  │
│  • DirectiveBriefPlanner (multi-item dictation checklists)  │
└──────────────────────────────────────────────────────────┘
```

## Key Features

- **Declarative SwiftUI Modifiers with Smart Defaults:** `.directiveAction(...)`, `.directiveTrigger(...)`, `.directiveControl(...)`, and ambient `.directiveScope(...)`. Views auto-register on appear and clean up on disappear.
- **Parallel + Sequential Wave Planner:** Independent devices/axes execute concurrently (`TaskGroup`), while same-lane hardware queues (`.serial(lane: "usb-cam-a1")`) stay strictly serialized.
- **Mid-Sentence Override & Coalescing:** Corrections like *"f/2.8, no wait f/4"* cancel superseded targets before they hit hardware.
- **Stateful Memory & Checkpoints:** Automatic `previousValue` capture enables *"undo"*, *"go back to the previous aperture"*, and named scene snapshots (*"back to one"*).
- **Safety Tiering:** `.immediate`, `.confirm`, and `.guarded` (opt-in only for high-impact actions like stopping a live recording or unlocking a door).
- **Dictation Brief Mode:** Speak a multi-item brief on the go; `DirectiveBriefPlanner` splits read-only **Checks** from **Actions** into a runnable pre-flight checklist.
- **Offline First, Cloud Ready:** Uses Apple's on-device `FoundationModels` + `Speech` by default (zero API keys, works in Airplane Mode), with a pluggable `OpenAIRealtimeBrain` backed by `DirectiveKeychainStore` (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`).

## License

MIT License — see [LICENSE](LICENSE).

Built by [Pranali](https://pranali.io).
