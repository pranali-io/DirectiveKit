import Foundation
import Testing
@testable import DirectiveKit

@MainActor private final class MockCameraState {
    var iso: Int
    var iris: String
    var kelvin: Int
    var recording = false
    let isoChoices: [Int]
    let irisChoices: [String]
    var executionLog: [String] = []

    init(iso: Int, iris: String, kelvin: Int = 3400, isoChoices: [Int], irisChoices: [String]) {
        self.iso = iso
        self.iris = iris
        self.kelvin = kelvin
        self.isoChoices = isoChoices
        self.irisChoices = irisChoices
    }

    func register(in engine: DirectiveEngine, scope: String) {
        let lane = "usb-\(scope)"
        engine.registry.register(
            DirectiveActionDescriptor(
                id: "camera.iso", scope: scope, title: "ISO",
                synonyms: ["sensitivity", "gain"],
                parameter: .discrete(choices: isoChoices.map(String.init)),
                execution: .serial(lane: lane)
            ),
            currentValue: { .number(Double(self.iso)) }
        ) { inv in
            let prev = self.iso
            var clamped = false
            switch inv.value {
            case .number(let n):
                if let match = self.isoChoices.min(by: { abs($0 - Int(n)) < abs($1 - Int(n)) }) { self.iso = match }
            case .delta(let d):
                if let idx = self.isoChoices.firstIndex(of: self.iso) {
                    let nextIdx = min(max(idx + d, 0), self.isoChoices.count - 1)
                    clamped = (nextIdx != idx + d)
                    self.iso = self.isoChoices[nextIdx]
                }
            default: break
            }
            self.executionLog.append("\(scope).iso=\(self.iso)")
            return DirectiveActionOutcome(
                spokenSummary: "\(scope) ISO \(self.iso)",
                previousValue: .number(Double(prev)),
                appliedValue: .number(Double(self.iso)),
                clamped: clamped
            )
        }

        engine.registry.register(
            DirectiveActionDescriptor(
                id: "camera.iris", scope: scope, title: "Iris",
                synonyms: ["aperture", "f-stop"],
                parameter: .discrete(choices: irisChoices),
                execution: .serial(lane: lane)
            ),
            currentValue: { .text(self.iris) }
        ) { inv in
            let prev = self.iris
            var clamped = false
            switch inv.value {
            case .text(let s):
                let normalized = s.lowercased().hasPrefix("f/") ? s.lowercased() : "f/\(s)"
                if let exact = self.irisChoices.first(where: { $0.lowercased() == normalized }) {
                    self.iris = exact
                }
            case .number(let n):
                let target = n.truncatingRemainder(dividingBy: 1) == 0 ? "f/\(Int(n))" : "f/\(n)"
                if let exact = self.irisChoices.first(where: { $0.lowercased() == target }) { self.iris = exact }
            case .delta(let d):
                if let idx = self.irisChoices.firstIndex(of: self.iris) {
                    let nextIdx = min(max(idx + d, 0), self.irisChoices.count - 1)
                    clamped = (nextIdx != idx + d)
                    self.iris = self.irisChoices[nextIdx]
                }
            default: break
            }
            self.executionLog.append("\(scope).iris=\(self.iris)")
            return DirectiveActionOutcome(
                spokenSummary: "\(scope) \(self.iris)",
                previousValue: .text(prev),
                appliedValue: .text(self.iris),
                clamped: clamped
            )
        }

        engine.registry.register(
            DirectiveActionDescriptor(
                id: "camera.kelvin", scope: scope, title: "Kelvin",
                synonyms: ["color temp", "white balance temp"],
                parameter: .numeric(range: 2500...9900, step: 100, unit: "K"),
                execution: .serial(lane: lane)
            ),
            currentValue: { .number(Double(self.kelvin)) }
        ) { inv in
            let prev = self.kelvin
            switch inv.value {
            case .number(let n): self.kelvin = min(max(Int(n), 2500), 9900)
            case .delta(let d): self.kelvin = min(max(self.kelvin + d * 100, 2500), 9900)
            default: break
            }
            self.executionLog.append("\(scope).kelvin=\(self.kelvin)")
            return DirectiveActionOutcome(
                spokenSummary: "\(scope) \(self.kelvin)K",
                previousValue: .number(Double(prev)),
                appliedValue: .number(Double(self.kelvin))
            )
        }

        engine.registry.register(
            DirectiveActionDescriptor(
                id: "camera.record", scope: scope, title: "Record",
                parameter: .toggle, safety: .guarded,
                execution: .serial(lane: lane), guardKey: "allowVoiceRecord"
            ),
            currentValue: { .bool(self.recording) }
        ) { inv in
            let prev = self.recording
            if case .bool(let b) = inv.value { self.recording = b }
            return DirectiveActionOutcome(
                spokenSummary: self.recording ? "Rolling" : "Cut",
                previousValue: .bool(prev), appliedValue: .bool(self.recording)
            )
        }
    }
}

@Test @MainActor func midSentenceOverrideAndPreviousSettingUndoMemory() async {
    let engine = DirectiveEngine(lexicons: [.universal, .setProduction], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let a1 = MockCameraState(iso: 1600, iris: "f/2.8", isoChoices: [800, 1600, 2000, 3200], irisChoices: ["f/2.8", "f/4", "f/5.6", "f/8"])
    a1.register(in: engine, scope: "ILCE-1")
    engine.registry.setFocusScope("ILCE-1")

    // Mid-sentence override: "change to f/2.8, no wait f/4" -> lands directly on f/4
    _ = await engine.process(utterance: "change to f/2.8, no wait f/4")
    #expect(a1.iris == "f/4")

    // Change to f/8
    _ = await engine.process(utterance: "change to f/8")
    #expect(a1.iris == "f/8")

    // Stateful memory: "go back to the previous setting" -> restores f/4!
    let undoResults = await engine.process(utterance: "go back to the previous setting")
    #expect(undoResults.first?.status == .executed)
    #expect(a1.iris == "f/4")
}

@Test @MainActor func parallelAcrossDifferentCamerasAndSerialWithinSameCameraLane() async {
    let engine = DirectiveEngine(lexicons: [.universal, .setProduction], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let a1 = MockCameraState(iso: 1600, iris: "f/6.3", isoChoices: [1600, 2000, 2500], irisChoices: ["f/4", "f/5.6", "f/6.3", "f/7.1"])
    let fx30 = MockCameraState(iso: 3200, iris: "f/4", isoChoices: [3200, 4000, 5000], irisChoices: ["f/4", "f/4.5", "f/5.6"])
    a1.register(in: engine, scope: "ILCE-1")
    fx30.register(in: engine, scope: "ILME-FX30")

    // Independent cameras run in the same parallel wave (wave 0); second action on same camera schedules in wave 1
    let plan = try! await engine.hybridBrain.interpret(
        utterance: "on A1 ISO 2000 and on FX30 ISO 4000 and on A1 f/7.1",
        registry: engine.registry,
        memory: engine.memory
    )
    let (waves, _) = engine.pipeline.planWaves(from: plan.commands)
    #expect(waves.count == 2)
    #expect(waves[0].count == 2) // A1 ISO + FX30 ISO concurrently!
    #expect(waves[1].count == 1) // A1 Iris serialized after A1 ISO on lane usb-ILCE-1!

    let results = await engine.pipeline.execute(plan)
    #expect(results.allSatisfy { $0.status == .executed })
    #expect(a1.iso == 2000)
    #expect(a1.iris == "f/7.1")
    #expect(fx30.iso == 4000)
}

@Test @MainActor func safetyGuardBlocksVoiceRecordUntilExplicitlyEnabled() async {
    let engine = DirectiveEngine(lexicons: [.universal, .setProduction], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let a1 = MockCameraState(iso: 1600, iris: "f/4", isoChoices: [1600], irisChoices: ["f/4"])
    a1.register(in: engine, scope: "ILCE-1")
    engine.registry.setFocusScope("ILCE-1")

    let blocked = await engine.process(utterance: "roll camera")
    #expect(blocked.first?.status == .blockedBySafety)
    #expect(!a1.recording)

    engine.registry.setGuard("allowVoiceRecord", enabled: true)
    let allowed = await engine.process(utterance: "roll camera")
    #expect(allowed.first?.status == .executed)
    #expect(a1.recording)
}

@Test @MainActor func backToOneCheckpointAndADGafferIdioms() async {
    let engine = DirectiveEngine(lexicons: [.universal, .setProduction], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let a1 = MockCameraState(iso: 1600, iris: "f/4", kelvin: 3400, isoChoices: [1600, 2000, 2500], irisChoices: ["f/2.8", "f/4", "f/5.6"])
    a1.register(in: engine, scope: "ILCE-1")
    engine.registry.setFocusScope("ILCE-1")

    engine.saveBaselineMark(named: "one")
    _ = await engine.process(utterance: "warm it up and up a third")
    #expect(a1.kelvin == 3600)
    #expect(a1.iso == 2000)

    _ = await engine.process(utterance: "back to one")
    #expect(a1.kelvin == 3400)
    #expect(a1.iso == 1600)
}

@Test @MainActor func dictationBriefSeparatesChecksAndActions() async throws {
    let engine = DirectiveEngine(lexicons: [.universal, .setProduction], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    let a1 = MockCameraState(iso: 1600, iris: "f/4", kelvin: 3400, isoChoices: [1600, 2000, 3200], irisChoices: ["f/2.8", "f/4", "f/5.6"])
    a1.register(in: engine, scope: "ILCE-1")
    engine.registry.setFocusScope("ILCE-1")

    var gateChecked = false
    engine.registry.register(
        DirectiveActionDescriptor(id: "rig.gate_check", title: "Gate Check", isReadOnlyCheck: true)
    ) { _ in
        gateChecked = true
        return DirectiveActionOutcome(spokenSummary: "Gate clean")
    }

    let brief = try await engine.dictateBrief("Check the gate. Set A1 ISO 3200. Set A1 to 5600 kelvin.")
    #expect(brief.checks.count == 1)
    #expect(brief.actions.count == 2)

    await engine.briefPlanner.runActiveBrief()
    #expect(gateChecked)
    #expect(a1.iso == 3200)
    #expect(a1.kelvin == 5600)
}

@Test @MainActor func generalPurposeConsumerSmartHomeAndCustomAliasDemo() async {
    // Proves DirectiveKit generalizes cleanly to any consumer app or hardware with custom user aliases.
    let engine = DirectiveEngine(lexicons: [.universal, .smartHome], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false
    var dimmer = 50.0
    engine.registry.register(
        DirectiveActionDescriptor(
            id: "lights.brightness", scope: "living_room", title: "Brightness",
            synonyms: ["dimmer", "lights"], parameter: .numeric(range: 0...100, step: 10, unit: "%")
        ),
        currentValue: { .number(dimmer) }
    ) { inv in
        let prev = dimmer
        if case .number(let n) = inv.value { dimmer = n }
        return DirectiveActionOutcome(spokenSummary: "Lights \(Int(dimmer))%", previousValue: .number(prev), appliedValue: .number(dimmer))
    }
    engine.registry.setFocusScope("living_room")

    // Custom user heuristic alias
    engine.heuristics.setUserAlias(phrase: "full bright", expandsTo: "set brightness 100")
    _ = await engine.process(utterance: "full bright")
    #expect(dimmer == 100)

    _ = await engine.process(utterance: "movie night")
    #expect(dimmer == 15)

    _ = await engine.process(utterance: "undo")
    #expect(dimmer == 100)
}

@Test func brainJSONParserDecodesStructuredLLMOutput() {
    let raw = """
    [{"actionID":"camera.iso","scope":"ILCE-1","valueType":"number","value":2000,"waitForPrevious":false,"isUndo":false},
     {"actionID":"camera.iris","scope":"ILCE-1","valueType":"text","value":"f/4","waitForPrevious":true,"isUndo":false}]
    """
    let parsed = DirectiveBrainJSONParser.parseCommands(from: raw)
    #expect(parsed.count == 2)
    #expect(parsed[0].actionID == "camera.iso")
    #expect(parsed[0].value == .number(2000))
    #expect(parsed[1].waitForPrevious == true)
    #expect(parsed[1].value == .text("f/4"))
}

@Test @MainActor func scopeSafetyUndoAndBoundaryRegressions() async throws {
    let engine = DirectiveEngine(lexicons: [.universal, .setProduction], aliasPersistenceKey: nil)
    engine.feedback.whisperEnabled = false

    // 1. Explicit scope never falls back to a different camera
    let a1 = MockCameraState(iso: 1600, iris: "f/4", kelvin: 3400, isoChoices: [800, 1600, 2000, 18000], irisChoices: ["f/2.8", "f/4", "f/5.6"])
    a1.register(in: engine, scope: "ILCE-1")
    engine.registry.setFocusScope("ILCE-1")
    let wrongScope = await engine.process(utterance: "set FX30 ISO 2000")
    #expect(wrongScope.first?.status == .notFound)
    #expect(a1.iso == 1600)

    // 2. Boundary-aware discrete choice matching: "ISO 18000" must NOT match "800"
    _ = await engine.process(utterance: "set A1 ISO 18000")
    #expect(a1.iso == 18000)

    // 3. Decimal preservation in Brief Planner ("f/2.8" stays one clause!)
    let brief = try await engine.dictateBrief("Set A1 to f/2.8. Set A1 ISO 1600.")
    #expect(brief.items.count == 2)
    #expect(brief.items[0].rawClause.contains("f/2.8"))

    // 4. Undo obeys safety guard (never bypasses guard when re-disabled) and preserves history on failure
    @MainActor final class RecBox { var allowMutate = true; var recState = false }
    let box = RecBox()
    engine.registry.setGuard("rec.guard", enabled: true)
    engine.registry.register(
        DirectiveActionDescriptor(id: "camera.rec", title: "Rec", parameter: .toggle, safety: .guarded, guardKey: "rec.guard"),
        currentValue: { .bool(box.recState) }
    ) { inv in
        if !box.allowMutate { return DirectiveActionOutcome(succeeded: false, spokenSummary: "offline") }
        let prev = box.recState
        box.recState = inv.value.asBool ?? true
        return DirectiveActionOutcome(succeeded: true, spokenSummary: "rec", previousValue: .bool(prev), appliedValue: .bool(box.recState))
    }
    _ = await engine.process(utterance: "set rec on")
    #expect(box.recState == true)
    // Disable guard -> undo MUST be blocked by safety!
    engine.registry.setGuard("rec.guard", enabled: false)
    let blockedUndo = await engine.process(utterance: "undo rec")
    #expect(blockedUndo.first?.status == .blockedBySafety)
    #expect(box.recState == true)

    // Re-enable guard, simulate transient failure -> history record MUST remain for retry!
    engine.registry.setGuard("rec.guard", enabled: true)
    box.allowMutate = false
    let failedUndo = await engine.process(utterance: "undo rec")
    #expect(failedUndo.first?.status == .failed)
    box.allowMutate = true
    let retryUndo = await engine.process(utterance: "undo rec")
    #expect(retryUndo.first?.status == .executed)
    #expect(box.recState == false)

    // 5. Huge/overflow JSON delta never traps
    let overflowParsed = DirectiveBrainJSONParser.parseCommands(from: #"[{"actionID":"camera.iso","valueType":"delta","value":1e20}]"#)
    #expect(overflowParsed.count == 1)
    #expect(overflowParsed[0].value == .none)
    #expect(DirectiveValue.number(1e20).asInt == nil)

    // 6. Chaining a scoped camera command with a global check ("... then check the gate") resolves cleanly
    @MainActor final class GateBox { var checked = false }
    let gate = GateBox()
    engine.registry.register(DirectiveActionDescriptor(id: "rig.gate_check", title: "Gate Check", isReadOnlyCheck: true)) { _ in
        gate.checked = true
        return DirectiveActionOutcome(spokenSummary: "Gate good")
    }
    let chained = await engine.process(utterance: "Set A1 ISO 2000, then check the gate")
    #expect(chained.count == 2)
    #expect(chained.allSatisfy { $0.status == .executed })
    #expect(a1.iso == 2000)
    #expect(gate.checked == true)
}
