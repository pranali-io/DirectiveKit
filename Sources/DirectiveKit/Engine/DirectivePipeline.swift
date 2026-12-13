import Foundation
import Observation

/// Executes DirectivePlans in real time with parallel/sequential dependency waves,
/// mid-speech target coalescing/overrides, strict safety gating (including undo/checkpoints),
/// cross-plan serialization, and automatic undo memory.
@MainActor @Observable public final class DirectivePipeline {
    public struct PendingConfirmation: Identifiable, Sendable {
        public let id: UUID
        public let command: DirectiveCommand
        public let targetScope: String?
        public let registrationToken: UUID
    }

    public let registry: DirectiveRegistry
    public let memory: DirectiveMemory

    public private(set) var isExecuting = false
    public private(set) var lastResults: [DirectiveExecutionResult] = []
    public private(set) var pendingConfirmations: [PendingConfirmation] = []
    public var onLog: (@MainActor (String) -> Void)?
    public var onWhisperConfirmation: (@MainActor (String, Bool) -> Void)?

    private var runActive = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(registry: DirectiveRegistry, memory: DirectiveMemory) {
        self.registry = registry
        self.memory = memory
    }

    /// Acquires exclusive plan-level scheduling so two overlapping `execute` or `confirmPending`
    /// calls cannot bypass `.serial(lane:)` or `.exclusive` execution policies.
    private func acquireScheduler() async {
        if !runActive {
            runActive = true
            isExecuting = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func releaseScheduler() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            runActive = false
            isExecuting = false
        }
    }

    /// Compiles a flat list of commands into dependency-safe execution waves.
    public func planWaves(from commands: [DirectiveCommand]) -> (waves: [[DirectiveCommand]], superseded: [DirectiveCommand]) {
        // 1. Expand "*" wildcard scopes to all registered scopes for that action.
        var expanded: [DirectiveCommand] = []
        for cmd in commands {
            if cmd.scope == "*" && !cmd.isUndo && cmd.checkpointName == nil {
                let matches = registry.resolveAllScopes(actionID: cmd.actionID)
                if matches.isEmpty {
                    expanded.append(cmd)
                } else {
                    for (idx, entry) in matches.enumerated() {
                        expanded.append(DirectiveCommand(
                            actionID: cmd.actionID,
                            scope: entry.descriptor.scope,
                            value: cmd.value,
                            waitForPrevious: idx == 0 ? cmd.waitForPrevious : false
                        ))
                    }
                }
            } else {
                expanded.append(cmd)
            }
        }

        // 2. Coalesce consecutive/same-batch absolute overrides on the same (actionID, scope)
        // unless separated by an explicit waitForPrevious barrier or relative delta/undo.
        var kept: [DirectiveCommand] = []
        var superseded: [DirectiveCommand] = []
        for cmd in expanded {
            let isAbsoluteSet: Bool
            switch cmd.value {
            case .delta, .none: isAbsoluteSet = false
            case .bool, .number, .text: isAbsoluteSet = !cmd.isUndo && cmd.checkpointName == nil
            }
            if isAbsoluteSet && !cmd.waitForPrevious && cmd.actionID != DirectiveKnowledgeCatalog.explainActionID {
                if let prevIdx = kept.lastIndex(where: { $0.targetKey == cmd.targetKey && !$0.isUndo && $0.checkpointName == nil }) {
                    let hasBarrierAfter = kept[(prevIdx + 1)...].contains(where: \.waitForPrevious)
                    if !hasBarrierAfter {
                        superseded.append(kept.remove(at: prevIdx))
                    }
                }
            }
            kept.append(cmd)
        }

        // 3. Schedule into parallel waves respecting explicit barriers, exclusive actions, and serial lanes.
        var waves: [[DirectiveCommand]] = []
        var currentWave: [DirectiveCommand] = []
        var currentLanes: Set<String> = []
        var currentKeys: Set<String> = []

        func flushWave() {
            if !currentWave.isEmpty {
                waves.append(currentWave)
                currentWave = []
                currentLanes = []
                currentKeys = []
            }
        }

        for cmd in kept {
            let policy = registry.resolve(actionID: cmd.actionID, scope: cmd.scope)?.descriptor.execution ?? .parallel
            if cmd.waitForPrevious || cmd.isUndo || cmd.checkpointName != nil {
                flushWave()
            }
            switch policy {
            case .exclusive:
                flushWave()
                waves.append([cmd])
            case .serial(let lane):
                if currentLanes.contains(lane) || currentKeys.contains(cmd.targetKey) {
                    flushWave()
                }
                currentWave.append(cmd)
                currentLanes.insert(lane)
                currentKeys.insert(cmd.targetKey)
            case .parallel:
                if currentKeys.contains(cmd.targetKey) {
                    flushWave()
                }
                currentWave.append(cmd)
                currentKeys.insert(cmd.targetKey)
            }
        }
        flushWave()
        return (waves, superseded)
    }

    @discardableResult
    public func execute(_ plan: DirectivePlan) async -> [DirectiveExecutionResult] {
        await acquireScheduler()
        defer { releaseScheduler() }
        let startClock = ContinuousClock.now
        let intentCat = DirectiveIntentCategory.classify(commands: plan.commands)

        let (waves, superseded) = planWaves(from: plan.commands)
        onLog?("DirectivePipeline start brain=\(plan.brainSource) cmds=\(plan.commands.count) waves=\(waves.count) superseded=\(superseded.count)")

        var results: [DirectiveExecutionResult] = superseded.map {
            DirectiveExecutionResult(command: $0, status: .superseded, spokenSummary: "Superseded", waveIndex: -1)
        }

        for (waveIndex, wave) in waves.enumerated() {
            if Task.isCancelled {
                break
            }
            if wave.count == 1 {
                let res = await runSingle(wave[0], utterance: plan.utterance, waveIndex: waveIndex)
                results.append(res)
            } else {
                let tasks = wave.map { cmd in
                    Task { @MainActor in
                        await self.runSingle(cmd, utterance: plan.utterance, waveIndex: waveIndex)
                    }
                }
                await withTaskCancellationHandler {
                    for task in tasks {
                        results.append(await task.value)
                    }
                } onCancel: {
                    for task in tasks { task.cancel() }
                }
            }
        }

        lastResults = results
        reportExecution(plan, results: results, waveCount: waves.count, supersededCount: superseded.count,
                        startClock: startClock, intentCategory: intentCat)
        let confirmedSummaries = results
            .filter { $0.status == .executed || $0.status == .clamped }
            .map(\.spokenSummary)
            .filter { !$0.isEmpty }
        if !confirmedSummaries.isEmpty {
            let hadClamp = results.contains { $0.status == .clamped }
            onWhisperConfirmation?(confirmedSummaries.prefix(3).joined(separator: ", "), !hadClamp)
        } else if let err = results.first(where: { $0.status == .failed || $0.status == .blockedBySafety }) {
            onWhisperConfirmation?(err.spokenSummary, false)
        }
        return results
    }

    /// Executes the ordered plan using the same registered handlers and safety gates as wave execution.
    /// Captures scoped target identity before the first effect and rechecks it before every dispatch.
    @discardableResult
    public func executeJourney(
        _ plan: DirectivePlan,
        pace: DirectiveJourneyPace = .guided,
        guidedStepDelay: Duration = .milliseconds(350),
        effectAwarePacing: Bool = false,
        isContextCurrent: @MainActor () -> Bool = { true },
        onProgress: @MainActor (DirectiveJourneyProgress) -> Void = { _ in }
    ) async -> [DirectiveExecutionResult] {
        let startClock = ContinuousClock.now
        let intentCategory = DirectiveIntentCategory.classify(commands: plan.commands)
        // Bind targets at submission, even if another run is already in progress.
        let commands = plan.commands.flatMap { command -> [DirectiveCommand] in
            guard command.scope == "*", !command.isUndo, command.checkpointName == nil else { return [command] }
            let scopes = registry.resolveAllScopes(actionID: command.actionID)
            return scopes.isEmpty ? [command] : scopes.map {
                DirectiveCommand(actionID: command.actionID, scope: $0.descriptor.scope, value: command.value, sourceClause: command.sourceClause)
            }
        }
        let entries = commands.map { registry.resolve(actionID: $0.actionID, scope: $0.scope) }

        await acquireScheduler()
        defer { releaseScheduler() }
        var results: [DirectiveExecutionResult] = []
        func report(_ active: String? = nil) {
            onProgress(DirectiveJourneyProgress(totalSteps: commands.count, activeStep: active, results: results))
        }

        for (index, command) in commands.enumerated() {
            guard !Task.isCancelled else { break }
            if index > 0 && pace == .guided &&
                (!effectAwarePacing || entries[index - 1]?.descriptor.presentation == .display) {
                do { try await Task.sleep(for: guidedStepDelay) } catch { break }
            }
            guard !Task.isCancelled else { break }

            let entry = entries[index]
            let current = registry.resolve(actionID: command.actionID, scope: command.scope)
            let blocker: String?
            if !isContextCurrent() || entry?.token != current?.token {
                blocker = "The original target changed"
            } else if command.actionID == DirectiveJourney.unresolvedAction {
                blocker = "Couldn’t match “\(command.value)”"
            } else if command.isUndo || command.checkpointName != nil {
                blocker = "Use the app’s undo or restore control"
            } else if entry == nil {
                blocker = "This control is unavailable"
            } else if command.value == .none, let parameter = entry?.descriptor.parameter, parameter != .trigger {
                blocker = "Specify a value for \(entry?.descriptor.title ?? "this control")"
            } else {
                blocker = nil
            }

            let result: DirectiveExecutionResult
            if let blocker {
                result = DirectiveExecutionResult(command: command, status: .notFound, spokenSummary: blocker, waveIndex: index)
            } else {
                report(entry?.descriptor.title)
                result = await runSingle(command, utterance: command.sourceClause ?? plan.utterance, waveIndex: index)
            }
            results.append(result)
            report()
            guard result.status == .executed else { break }
        }

        lastResults = results
        reportExecution(plan, results: results, waveCount: results.count, supersededCount: 0,
                        startClock: startClock, intentCategory: intentCategory)
        if Task.isCancelled {
            for step in results where step.status == .confirmationRequired {
                dismissPendingConfirmation(step.command.id)
            }
        }
        return results
    }

    private func reportExecution(
        _ plan: DirectivePlan, results: [DirectiveExecutionResult], waveCount: Int, supersededCount: Int,
        startClock: ContinuousClock.Instant, intentCategory: DirectiveIntentCategory
    ) {
        let elapsed = ContinuousClock.now - startClock
        let latencyMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        let reached = results.filter { $0.status != .superseded }
        let telemetry = DirectiveTelemetry.shared
        telemetry.emit(.waveExecuted(intentCategory: intentCategory, actionCount: reached.count, latencyMs: latencyMs))

        guard telemetry.isInteractionSharingEnabled() else { return }
        let executedCount = reached.filter { [.executed, .clamped].contains($0.status) }.count
        let blockedCount = reached.filter { [.blockedBySafety, .confirmationRequired].contains($0.status) }.count
        let failedCount = reached.filter { [.failed, .notFound].contains($0.status) }.count
        let outcome: String
        if plan.commands.isEmpty { outcome = "no_match" }
        else if Task.isCancelled { outcome = executedCount > 0 ? "partial_cancelled" : "cancelled" }
        else if blockedCount > 0 && executedCount == 0 { outcome = "blocked" }
        else if failedCount > 0 && executedCount == 0 { outcome = "failed" }
        else if blockedCount > 0 || failedCount > 0 { outcome = "partial" }
        else { outcome = "succeeded" }

        telemetry.emit(.intentTrace(DirectiveStructuralIntentTrace(
            intentCategory: intentCategory,
            brainKind: plan.brainSource,
            commandCount: plan.commands.count,
            waveCount: waveCount,
            supersededCount: supersededCount,
            actionIDs: plan.commands.map(\.actionID).filter { $0 != DirectiveJourney.unresolvedAction },
            hasCompoundBarrier: plan.commands.contains(where: \.waitForPrevious) || waveCount > 1,
            hasRelativeDelta: plan.commands.contains {
                if case .delta = $0.value { return true }
                return false
            },
            hasUndoOrCheckpoint: plan.commands.contains { $0.isUndo || $0.checkpointName != nil },
            blockedCount: blockedCount,
            failedCount: failedCount,
            latencyMs: latencyMs,
            outcome: outcome
        )))
    }

    public func dismissPendingConfirmation(_ id: UUID) {
        pendingConfirmations.removeAll { $0.id == id }
    }

    public func confirmPending(
        _ confirmationID: UUID, isContextCurrent: @MainActor () -> Bool = { true }
    ) async -> DirectiveExecutionResult? {
        await acquireScheduler()
        defer { releaseScheduler() }

        guard let idx = pendingConfirmations.firstIndex(where: { $0.id == confirmationID }) else { return nil }
        let pending = pendingConfirmations.remove(at: idx)
        // Verify original registration still exists with the exact token bound at request time
        guard !Task.isCancelled, isContextCurrent(),
              let entry = registry.resolve(actionID: pending.command.actionID, scope: pending.targetScope),
              entry.token == pending.registrationToken else {
            return DirectiveExecutionResult(command: pending.command, status: .notFound, spokenSummary: "Original target changed", waveIndex: 0)
        }
        return await executeEntry(entry, command: pending.command, value: pending.command.value, utterance: pending.command.sourceClause ?? "confirmed", waveIndex: 0, recordMemory: true)
    }

    private func checkSafety(for entry: DirectiveRegistry.Entry, command: DirectiveCommand, waveIndex: Int, bypassConfirm: Bool) -> DirectiveExecutionResult? {
        switch entry.descriptor.safety {
        case .immediate:
            return nil
        case .confirm:
            if !bypassConfirm {
                let pending = PendingConfirmation(
                    id: command.id,
                    command: command,
                    targetScope: entry.descriptor.scope,
                    registrationToken: entry.token
                )
                pendingConfirmations.append(pending)
                return DirectiveExecutionResult(command: command, status: .confirmationRequired, spokenSummary: "Confirm \(entry.descriptor.title)", waveIndex: waveIndex)
            }
            return nil
        case .guarded:
            if !registry.isGuardEnabled(entry.descriptor.guardKey ?? entry.descriptor.id) {
                return DirectiveExecutionResult(command: command, status: .blockedBySafety, spokenSummary: "\(entry.descriptor.title) voice guard off", waveIndex: waveIndex)
            }
            return nil
        }
    }

    private func runSingle(_ cmd: DirectiveCommand, utterance: String, waveIndex: Int, bypassConfirm: Bool = false) async -> DirectiveExecutionResult {
        // 1. Named checkpoint restore ("back to one") — obeys all safety tiers and reports partial failures cleanly.
        if let checkpointName = cmd.checkpointName {
            guard let snapshot = memory.checkpoint(named: checkpointName) else {
                return DirectiveExecutionResult(command: cmd, status: .notFound, spokenSummary: "No \(checkpointName) mark saved", waveIndex: waveIndex)
            }
            var attempted = 0
            var restored = 0
            var blocked = 0
            for (qualifiedKey, value) in snapshot.sorted(by: { $0.key < $1.key }) {
                if Task.isCancelled { break }
                let parts = qualifiedKey.components(separatedBy: "::")
                let scope: String? = parts.count == 2 ? parts[0] : nil
                let actionID = parts.count == 2 ? parts[1] : qualifiedKey
                guard let entry = registry.resolve(actionID: actionID, scope: scope) else { continue }
                attempted += 1
                if checkSafety(for: entry, command: DirectiveCommand(actionID: actionID, scope: scope, value: value), waveIndex: waveIndex, bypassConfirm: bypassConfirm) != nil {
                    blocked += 1
                    continue
                }
                let inv = DirectiveInvocation(actionID: actionID, scope: entry.descriptor.scope, value: value, utterance: utterance)
                if let out = try? await entry.handler(inv), out.succeeded {
                    restored += 1
                }
            }
            let allGood = attempted > 0 && restored == attempted
            let status: DirectiveExecutionResult.Status = allGood ? .executed : (blocked > 0 && restored == 0 ? .blockedBySafety : .failed)
            return DirectiveExecutionResult(command: cmd, status: status, spokenSummary: "Back to \(checkpointName), \(restored)/\(attempted) restored", waveIndex: waveIndex)
        }

        // 2. Undo / "go back to the previous setting" — peek first, obey safety gates, remove ONLY after success!
        if cmd.isUndo {
            let filterAction = cmd.actionID == "*" ? nil : cmd.actionID
            guard let previous = memory.lastChange(actionID: filterAction, scope: cmd.scope) else {
                return DirectiveExecutionResult(command: cmd, status: .notFound, spokenSummary: "Nothing to undo", waveIndex: waveIndex)
            }
            guard let entry = registry.resolve(actionID: previous.actionID, scope: previous.scope) else {
                return DirectiveExecutionResult(command: cmd, status: .notFound, spokenSummary: "Target unavailable", waveIndex: waveIndex)
            }
            if let blocked = checkSafety(for: entry, command: DirectiveCommand(actionID: previous.actionID, scope: previous.scope, value: previous.previousValue), waveIndex: waveIndex, bypassConfirm: bypassConfirm) {
                return blocked
            }
            do {
                let inv = DirectiveInvocation(actionID: previous.actionID, scope: entry.descriptor.scope, value: previous.previousValue, utterance: utterance)
                let outcome = try await entry.handler(inv)
                if outcome.succeeded {
                    memory.removeChange(id: previous.id)
                    DirectiveTelemetry.shared.emit(.undone(waveDepth: waveIndex + 1))
                }
                onLog?("DirectivePipeline undo \(previous.actionID) -> \(previous.previousValue) ok=\(outcome.succeeded)")
                return DirectiveExecutionResult(
                    command: cmd,
                    status: outcome.succeeded ? .executed : .failed,
                    spokenSummary: outcome.spokenSummary,
                    waveIndex: waveIndex
                )
            } catch {
                DirectiveTelemetry.shared.emit(.fault(stage: "undo_action", errorCode: "directive_action_failed", brainKind: nil))
                return DirectiveExecutionResult(command: cmd, status: .failed, spokenSummary: "Undo failed", waveIndex: waveIndex)
            }
        }

        // 3. Normal Layer 1 action lookup
        guard let entry = registry.resolve(actionID: cmd.actionID, scope: cmd.scope) else {
            return DirectiveExecutionResult(command: cmd, status: .notFound, spokenSummary: "Unknown action", waveIndex: waveIndex)
        }

        // 4. Safety tier checks
        if let blocked = checkSafety(for: entry, command: cmd, waveIndex: waveIndex, bypassConfirm: bypassConfirm) {
            return blocked
        }

        return await executeEntry(entry, command: cmd, value: cmd.value, utterance: utterance, waveIndex: waveIndex, recordMemory: true)
    }

    private func executeEntry(
        _ entry: DirectiveRegistry.Entry,
        command cmd: DirectiveCommand,
        value: DirectiveValue,
        utterance: String,
        waveIndex: Int,
        recordMemory: Bool
    ) async -> DirectiveExecutionResult {
        let capturedBefore = entry.currentValueProvider?()
        do {
            let inv = DirectiveInvocation(actionID: entry.descriptor.id, scope: entry.descriptor.scope, value: value, utterance: utterance)
            let outcome = try await entry.handler(inv)
            if recordMemory && outcome.succeeded && !entry.descriptor.isReadOnlyCheck {
                if let prev = outcome.previousValue ?? capturedBefore,
                   let applied = outcome.appliedValue ?? (value == .none ? nil : value) {
                    memory.record(
                        actionID: entry.descriptor.id,
                        scope: entry.descriptor.scope,
                        previousValue: prev,
                        appliedValue: applied,
                        utterance: utterance
                    )
                }
            }
            let status: DirectiveExecutionResult.Status = !outcome.succeeded ? .failed : (outcome.clamped ? .clamped : .executed)
            onLog?("DirectivePipeline wave=\(waveIndex) \(entry.descriptor.qualifiedKey) val=\(value) status=\(status.rawValue)")
            return DirectiveExecutionResult(command: cmd, status: status, spokenSummary: outcome.spokenSummary, waveIndex: waveIndex)
        } catch {
            onLog?("DirectivePipeline wave=\(waveIndex) \(entry.descriptor.qualifiedKey) error")
            DirectiveTelemetry.shared.emit(.fault(stage: "execute_action", errorCode: "directive_action_failed", brainKind: nil))
            return DirectiveExecutionResult(command: cmd, status: .failed, spokenSummary: "\(entry.descriptor.title) failed", waveIndex: waveIndex)
        }
    }
}
