import Foundation
import Observation
import SwiftUI

/// High-level plug-and-play facade bundling DirectiveKit's 3 layers:
/// Layer 1 (DirectiveRegistry) + Layer 2 (DirectiveHeuristicLayer) + Layer 3 (Pluggable Brains & Audio).
@MainActor @Observable public final class DirectiveEngine {
    public enum BrainPreference: String, CaseIterable, Identifiable, Sendable {
        case appleOnDevice = "Apple On-Device"
        case openAIRealtime = "OpenAI Realtime"
        case deterministicOnly = "Offline Rules"
        public var id: Self { self }
    }

    public let registry = DirectiveRegistry()
    public let memory = DirectiveMemory()
    public let heuristics: DirectiveHeuristicLayer
    public let pipeline: DirectivePipeline
    public let briefPlanner: DirectiveBriefPlanner
    public let speech = DirectiveSpeechInput()
    public let feedback = DirectiveVoiceFeedback()

    public let appleBrain = AppleFoundationBrain()
    public let openAIBrain: OpenAIRealtimeBrain
    public let hybridBrain: HybridDirectiveBrain
    public let knowledge = DirectiveKnowledgeCatalog()
    public private(set) var lastKnowledgeAnswer: DirectiveKnowledgeAnswer?

    public var brainPreference: BrainPreference = .appleOnDevice {
        didSet { syncBrainSelection() }
    }
    public private(set) var lastUtterance = ""
    public private(set) var lastStatusSummary = "Ready"

    public var commandJourneyEnabled = false
    @ObservationIgnored public private(set) lazy var voiceSession = DirectiveVoiceSession(engine: self)
    /// Time between guided actions so the user can follow changes in the host app.
    /// Explicit fast commands skip this delay.
    public var guidedCommandStepDelay: Duration = .milliseconds(350)
    public var useEffectAwareCommandPacing = false
    public private(set) var commandPanelCloseCount = 0

    /// Lets a host expose a modal or external destination after the command panel closes.
    public func closeCommandPanel() {
        commandPanelCloseCount += 1
        voiceSession.closeComposer()
    }
    public var commandContext: (@MainActor () -> String)?
    public var onCommandBlocked: (@MainActor (DirectiveExecutionResult) -> Void)?
    /// Called synchronously when a final spoken command is submitted. The returned
    /// completion receives the results of the initial run unless the run is cancelled.
    /// Typed input, partial recognition, brief dictation and confirmation replays are excluded.
    /// Treat the text as sensitive and check consent at submission and completion.
    @ObservationIgnored public var onSpokenCommandSubmitted: (@MainActor (String) -> SpokenCommandCompletion?)?
    public typealias SpokenCommandCompletion = @MainActor ([DirectiveExecutionResult]) -> Void
    public private(set) var commandBusy = false
    /// True from the moment a command is accepted until it has fully finished.
    /// Unlike `commandBusy`, it also covers the gap before a submitted command starts running.
    public var commandInFlight: Bool { commandTask != nil || commandBusy }
    public private(set) var commandProgress: DirectiveJourneyProgress?
    public private(set) var commandConfirmation: DirectiveExecutionResult?
    private var commandTask: Task<Void, Never>?
    private var confirmationContext: String?

    public init(
        lexicons: [DirectiveLexicon] = [.universal],
        aliasPersistenceKey: String? = "directivekit.userAliases.v1",
        openAIKeychainAccount: String = "openai.realtime.apikey"
    ) {
        let heur = DirectiveHeuristicLayer(lexicons: lexicons, persistenceKey: aliasPersistenceKey)
        let pipe = DirectivePipeline(registry: registry, memory: memory)
        self.heuristics = heur
        self.pipeline = pipe
        self.briefPlanner = DirectiveBriefPlanner(registry: registry, pipeline: pipe)
        self.openAIBrain = OpenAIRealtimeBrain(keychainAccount: openAIKeychainAccount)
        self.hybridBrain = HybridDirectiveBrain(heuristics: heur, llmBrain: appleBrain)

        pipe.onWhisperConfirmation = { [weak self] text, ok in
            self?.lastStatusSummary = text
            self?.feedback.announce(text, success: ok)
        }
        speech.onFinalUtterance = { [weak self] utterance in
            guard let self else { return }
            let isBrief = self.speech.listeningMode == .briefDictation
            let completion = isBrief ? nil : self.onSpokenCommandSubmitted?(utterance)
            Task { @MainActor in
                if isBrief {
                    _ = try? await self.dictateBrief(utterance)
                } else {
                    let results = await self.process(utterance: utterance)
                    if !Task.isCancelled { completion?(results) }
                }
            }
        }
        syncBrainSelection()
        registerKnowledgeAction()
    }

    private func registerKnowledgeAction() {
        registry.register(DirectiveActionDescriptor(
            id: DirectiveKnowledgeCatalog.explainActionID,
            title: "Explain feature",
            summary: "Answers a question about an app feature without changing settings.",
            parameter: .text(placeholder: "Question"),
            safety: .immediate,
            execution: .parallel,
            isReadOnlyCheck: true,
            presentation: .display
        )) { [weak self] inv in
            guard let self else {
                return DirectiveActionOutcome(succeeded: false, spokenSummary: "Help unavailable")
            }
            let query = inv.value.asString ?? inv.utterance
            if let answer = self.knowledge.answer(for: query, registry: self.registry) {
                self.lastKnowledgeAnswer = answer
                return DirectiveActionOutcome(spokenSummary: "\(answer.title): \(answer.explanation)")
            }
            self.lastKnowledgeAnswer = nil
            return DirectiveActionOutcome(
                succeeded: false,
                spokenSummary: "No feature guide matched that question. Try opening Quick Guide."
            )
        }
    }

    private func syncBrainSelection() {
        switch brainPreference {
        case .appleOnDevice:
            hybridBrain.llmBrain = appleBrain
        case .openAIRealtime:
            hybridBrain.llmBrain = openAIBrain
        case .deterministicOnly:
            hybridBrain.llmBrain = nil
        }
    }

    public var activeBrainLabel: String {
        switch brainPreference {
        case .appleOnDevice:
            return appleBrain.isAvailable ? "Apple On-Device + Rules" : "Offline Rules (Apple Intelligence unavailable)"
        case .openAIRealtime:
            return openAIBrain.isAvailable ? "OpenAI Realtime + Rules" : "OpenAI Realtime (Key not set)"
        case .deterministicOnly:
            return "Offline Rules"
        }
    }

    /// Interprets and executes a live spoken or typed utterance immediately through the 3-layer pipeline.
    @discardableResult
    public func process(utterance: String) async -> [DirectiveExecutionResult] {
        if let questionClauses = pureQuestionClauses(in: utterance) {
            return questionClauses.map { answerKnowledgeQuestion($0) }
        }
        if commandJourneyEnabled {
            return await runCommand(utterance, context: commandContext?())
        }
        lastUtterance = utterance
        let startClock = ContinuousClock.now
        do {
            let plan = try await hybridBrain.interpret(utterance: utterance, registry: registry, memory: memory)
            let elapsed = ContinuousClock.now - startClock
            let ms = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            let cat = DirectiveIntentCategory.classify(commands: plan.commands)
            DirectiveTelemetry.shared.emit(.interpreted(intentCategory: cat, brainKind: plan.brainSource, latencyMs: ms))
            if plan.commands.isEmpty {
                lastStatusSummary = "Not recognized"
                return []
            }
            return await pipeline.execute(plan)
        } catch {
            lastStatusSummary = "Voice error"
            DirectiveTelemetry.shared.emit(.fault(stage: "interpret", errorCode: "directive_brain_failed", brainKind: brainPreference.rawValue))
            return []
        }
    }

    /// Registers a host-owned route. Use the same handler as the app’s navigation control.
    /// An OS picker or settings link can also use this seam, with app-owned availability checks.
    @discardableResult
    public func registerNavigation(
        id: String, title: String, synonyms: [String] = [],
        perform: @escaping @MainActor () -> DirectiveActionOutcome
    ) -> UUID {
        registry.register(DirectiveActionDescriptor(id: id, title: title, synonyms: synonyms, execution: .exclusive,
                                                      presentation: .display)) { _ in
            perform()
        }
    }

    public func submitCommand(_ utterance: String) {
        submitCommand(utterance, spoken: false)
    }

    func submitSpokenCommand(_ utterance: String) {
        submitCommand(utterance, spoken: true)
    }

    private func submitCommand(_ utterance: String, spoken: Bool) {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let questions = pureQuestionClauses(in: trimmed)
        guard questions != nil || !commandInFlight else { return }
        let completion = spoken ? onSpokenCommandSubmitted?(utterance) : nil
        if let questionClauses = questions {
            let canUpdateSession = !commandBusy && commandTask == nil && commandConfirmation == nil
            if canUpdateSession {
                voiceSession.commandWillRun()
            }
            var results: [DirectiveExecutionResult] = []
            for clause in questionClauses {
                results.append(answerKnowledgeQuestion(clause))
            }
            if canUpdateSession {
                commandProgress = DirectiveJourneyProgress(totalSteps: results.count, activeStep: nil, results: results)
                if let last = results.last, last.status == .failed {
                    onCommandBlocked?(last)
                }
                voiceSession.commandDidFinish()
            }
            completion?(results)
            return
        }
        let context = commandContext?()
        commandTask = Task { [weak self] in
            guard let self else { return }
            defer { self.commandTask = nil }
            let results = await self.runCommand(utterance, context: context)
            if !Task.isCancelled { completion?(results) }
        }
    }

    private func pureQuestionClauses(in utterance: String) -> [String]? {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if DirectiveKnowledgeCatalog.isQuestionUtterance(trimmed),
           trimmed.range(of: #"(?i)\b(?:and|then)\s+(?:explain|describe|define|what|why|how)\b"#, options: .regularExpression) == nil {
            return [trimmed]
        }
        let pattern = #"(?i)\s+(?:and\s+then|then|and)\s+(?=(?:explain|describe|define|what|why|how)\b)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = trimmed as NSString
        let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }
        var clauses: [String] = []
        var cursor = 0
        for m in matches {
            let piece = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { clauses.append(piece) }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            let tail = ns.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty { clauses.append(tail) }
        }
        guard clauses.count > 1, clauses.allSatisfy({ DirectiveKnowledgeCatalog.isQuestionUtterance($0) }) else {
            return nil
        }
        return clauses
    }

    @discardableResult
    private func answerKnowledgeQuestion(_ utterance: String) -> DirectiveExecutionResult {
        lastUtterance = utterance
        let cmd = DirectiveCommand(actionID: DirectiveKnowledgeCatalog.explainActionID, value: .text(utterance))
        if let answer = knowledge.answer(for: utterance, registry: registry) {
            lastKnowledgeAnswer = answer
            let summary = "\(answer.title): \(answer.explanation)"
            lastStatusSummary = summary
            return DirectiveExecutionResult(command: cmd, status: .executed, spokenSummary: summary, waveIndex: 0)
        }
        lastKnowledgeAnswer = nil
        let fallback = "No feature guide matched that question. Try opening Quick Guide."
        lastStatusSummary = fallback
        return DirectiveExecutionResult(command: cmd, status: .failed, spokenSummary: fallback, waveIndex: 0)
    }

    public func cancelCommand() {
        commandTask?.cancel()
        dismissCommandConfirmation()
    }

    public func dismissCommandConfirmation() {
        guard let confirmation = commandConfirmation else { return }
        pipeline.dismissPendingConfirmation(confirmation.command.id)
        commandConfirmation = nil
        confirmationContext = nil
    }

    public func confirmCommandStep() async {
        guard !commandBusy, commandTask == nil, !Task.isCancelled,
              let confirmation = commandConfirmation else { return }
        commandBusy = true
        let id = confirmation.command.id
        let expected = confirmationContext
        commandConfirmation = nil
        confirmationContext = nil
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.commandTask = nil
                self.commandBusy = false
                self.voiceSession.commandDidFinish()
            }
            await self.runConfirmedCommandStep(id, context: expected)
        }
        commandTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func runConfirmedCommandStep(_ id: UUID, context expected: String?) async {
        let result = await pipeline.confirmPending(id, isContextCurrent: { self.commandContext?() == expected })
        if let result {
            let previous = commandProgress?.results.dropLast() ?? []
            commandProgress = DirectiveJourneyProgress(totalSteps: commandProgress?.totalSteps ?? 1,
                                                      activeStep: nil, results: Array(previous) + [result])
            lastStatusSummary = result.spokenSummary
        }
    }

    private func runCommand(_ utterance: String, context: String?) async -> [DirectiveExecutionResult] {
        guard !commandBusy, !Task.isCancelled else { return [] }
        dismissCommandConfirmation()
        commandBusy = true
        voiceSession.commandWillRun()
        defer { commandBusy = false; voiceSession.commandDidFinish() }
        commandProgress = nil
        lastUtterance = utterance
        let startClock = ContinuousClock.now
        let request = DirectiveJourneyRequest(utterance)
        let plan = hybridBrain.deterministic.plan(utterance: request.utterance, registry: registry,
                                                   memory: memory, preservingGaps: true)
        let elapsed = ContinuousClock.now - startClock
        let latencyMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        DirectiveTelemetry.shared.emit(.interpreted(intentCategory: DirectiveIntentCategory.classify(commands: plan.commands),
                                                     brainKind: plan.brainSource, latencyMs: latencyMs))
        lastStatusSummary = "Running"
        let results = await pipeline.executeJourney(plan, pace: request.pace, guidedStepDelay: guidedCommandStepDelay,
                                                    effectAwarePacing: useEffectAwareCommandPacing, isContextCurrent: {
            self.commandContext?() == context
        }) { progress in
            self.commandProgress = progress
        }
        if Task.isCancelled {
            lastStatusSummary = "Stopped"
        } else if let last = results.last {
            lastStatusSummary = last.spokenSummary
            if last.status == .confirmationRequired {
                commandConfirmation = last
                confirmationContext = context
            } else if commandContext?() == context,
                      [.failed, .notFound, .blockedBySafety].contains(last.status) {
                onCommandBlocked?(last)
            }
        } else {
            lastStatusSummary = "No command heard"
        }
        return results
    }

    /// Parses a multi-sentence spoken brief into an inspectable checklist of checks and actions.
    public func dictateBrief(_ transcript: String) async throws -> DirectiveBrief {
        lastUtterance = transcript
        let brief = try await briefPlanner.buildBrief(from: transcript, using: hybridBrain)
        lastStatusSummary = "\(brief.checks.count) checks · \(brief.actions.count) actions"
        return brief
    }

    /// Saves a named baseline snapshot across all registered controls (enabling "back to one").
    public func saveBaselineMark(named name: String = "one") {
        memory.saveCheckpoint(named: name, snapshot: registry.captureSnapshot())
    }
}

// MARK: - SwiftUI Declarative Integration (Zero-Boilerplate View Modifiers)

private struct DirectiveEngineKey: EnvironmentKey {
    static let defaultValue: DirectiveEngine? = nil
}

private struct DirectiveScopeKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

public extension EnvironmentValues {
    var directiveEngine: DirectiveEngine? {
        get { self[DirectiveEngineKey.self] }
        set { self[DirectiveEngineKey.self] = newValue }
    }
    var directiveScope: String? {
        get { self[DirectiveScopeKey.self] }
        set { self[DirectiveScopeKey.self] = newValue }
    }
}

public extension View {
    /// Injects a DirectiveEngine into the SwiftUI environment so child views automatically register capabilities.
    func directiveEngine(_ engine: DirectiveEngine) -> some View {
        environment(\.directiveEngine, engine)
    }

    /// Sets the ambient target scope (e.g., "ILCE-1", "kitchen") inherited by descendant `.directiveAction` modifiers.
    func directiveScope(_ scope: String?) -> some View {
        environment(\.directiveScope, scope)
    }

    /// Makes any SwiftUI view immediately voice-controlled with smart defaults.
    func directiveAction(
        _ id: String,
        title: String? = nil,
        synonyms: [String] = [],
        parameter: DirectiveParameterKind = .trigger,
        safety: DirectiveSafetyTier = .immediate,
        execution: DirectiveExecutionPolicy = .parallel,
        isReadOnlyCheck: Bool = false,
        guardKey: String? = nil,
        currentValue: (@MainActor () -> DirectiveValue)? = nil,
        perform: @escaping @MainActor (DirectiveInvocation) async throws -> DirectiveActionOutcome
    ) -> some View {
        modifier(DirectiveActionViewModifier(
            id: id, title: title, synonyms: synonyms, parameter: parameter,
            safety: safety, execution: execution, isReadOnlyCheck: isReadOnlyCheck,
            guardKey: guardKey, currentValue: currentValue, perform: perform
        ))
    }

    /// Convenience modifier for simple trigger buttons with automatic confirmation summary.
    func directiveTrigger(
        _ id: String,
        title: String? = nil,
        synonyms: [String] = [],
        safety: DirectiveSafetyTier = .immediate,
        perform: @escaping @MainActor () -> Void
    ) -> some View {
        directiveAction(id, title: title, synonyms: synonyms, parameter: .trigger, safety: safety) { _ in
            perform()
            return DirectiveActionOutcome(spokenSummary: title ?? id)
        }
    }

    /// Convenience modifier binding any numeric control (Slider, Stepper, Dial) with automatic undo support.
    func directiveControl(
        _ id: String,
        title: String? = nil,
        synonyms: [String] = [],
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double = 1,
        unit: String? = nil
    ) -> some View {
        directiveAction(
            id,
            title: title,
            synonyms: synonyms,
            parameter: .numeric(range: range, step: step, unit: unit),
            currentValue: { .number(value.wrappedValue) }
        ) { inv in
            let prev = value.wrappedValue
            var next = prev
            switch inv.value {
            case .number(let n): next = n
            case .delta(let d): next = prev + Double(d) * step
            default: break
            }
            let clamped = min(max(next, range.lowerBound), range.upperBound)
            value.wrappedValue = clamped
            let unitSuffix = unit.map { " \($0)" } ?? ""
            return DirectiveActionOutcome(
                spokenSummary: "\(title ?? id) \(DirectiveValue.number(clamped))\(unitSuffix)",
                previousValue: .number(prev),
                appliedValue: .number(clamped),
                clamped: clamped != next
            )
        }
    }
}

private struct DirectiveActionViewModifier: ViewModifier {
    @Environment(\.directiveEngine) private var engine
    @Environment(\.directiveScope) private var scope

    let id: String
    let title: String?
    let synonyms: [String]
    let parameter: DirectiveParameterKind
    let safety: DirectiveSafetyTier
    let execution: DirectiveExecutionPolicy
    let isReadOnlyCheck: Bool
    let guardKey: String?
    let currentValue: (@MainActor () -> DirectiveValue)?
    let perform: @MainActor (DirectiveInvocation) async throws -> DirectiveActionOutcome

    @State private var registeredEngine: DirectiveEngine?
    @State private var registeredID: String?
    @State private var registeredScope: String?
    @State private var registrationToken: UUID?

    private var registrationIdentity: String {
        "\(engine.map { ObjectIdentifier($0).hashValue } ?? 0)|\(id)|\(scope ?? "")"
    }

    func body(content: Content) -> some View {
        content
            .onAppear { reconcile() }
            .onChange(of: registrationIdentity) { _, _ in reconcile() }
            .onDisappear { unregisterCurrent() }
    }

    private func reconcile() {
        unregisterCurrent()
        guard let engine else { return }
        let descriptor = DirectiveActionDescriptor(
            id: id, scope: scope, title: title, synonyms: synonyms,
            parameter: parameter, safety: safety, execution: execution,
            isReadOnlyCheck: isReadOnlyCheck, guardKey: guardKey
        )
        let token = engine.registry.register(descriptor, currentValue: currentValue, handler: perform)
        registeredEngine = engine
        registeredID = id
        registeredScope = scope
        registrationToken = token
    }

    private func unregisterCurrent() {
        if let prevEngine = registeredEngine, let prevID = registeredID {
            prevEngine.registry.unregister(id: prevID, scope: registeredScope, token: registrationToken)
        }
        registeredEngine = nil
        registeredID = nil
        registeredScope = nil
        registrationToken = nil
    }
}
