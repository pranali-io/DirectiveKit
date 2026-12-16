import Foundation
import Observation

/// Scene-owned inline command state. The engine owns this state so the control
/// can move between navigation bars without restarting a take or a journey.
@MainActor @Observable public final class DirectiveVoiceSession {
    public enum Phase: Equatable, Sendable {
        case idle, requesting, listening, finalizing, typing
    }

    public private(set) var phase = Phase.idle
    public private(set) var showsPermissionGuide = false
    public private(set) var message: String?
    public private(set) var offersSettings = false
    var opensDictationSettings = false
    public private(set) var showsResults = false
    public var draft = ""

    private static weak var microphoneOwner: DirectiveVoiceSession?
    private weak var engine: DirectiveEngine?
    private var active = false
    private var enabled = false
    private var sceneOwner: UUID?
    private var audioSuspended = false
    private var systemInterrupted = false
    private var pendingAuthorizedTake = false
    private var captureID: UUID?
    private var captureContext: String?
    private var captureTask: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var fadeTask: Task<Void, Never>?

    init(engine: DirectiveEngine) {
        self.engine = engine
    }

    public var hasInlineContent: Bool {
        phase != .idle || message != nil || showsResults ||
            engine?.commandBusy == true || engine?.commandConfirmation != nil
    }

    public var requiresExpandedFeedback: Bool {
        phase == .typing || message != nil || engine?.commandConfirmation != nil || blocked != nil
    }

    var blocked: DirectiveExecutionResult? {
        guard showsResults, let last = engine?.commandProgress?.results.last,
              last.status != .executed, last.status != .confirmationRequired else { return nil }
        return last
    }

    var canUsePrimaryAction: Bool {
        enabled && phase != .requesting && phase != .finalizing
    }

    public var statusLabel: String? {
        if engine?.commandBusy == true { return "Running" }
        switch phase {
        case .requesting: return "Opening microphone"
        case .listening: return "Listening"
        case .finalizing: return "Transcribing"
        case .typing: return nil
        case .idle: return nil
        }
    }

    /// Call synchronously before starting local audio that must own the
    /// microphone/session. The host may aggregate several reasons.
    public func setAudioSuspended(_ value: Bool) {
        guard audioSuspended != value else { return }
        audioSuspended = value
        if value { cancelAudioPreparation() }
    }

    func setSystemInterrupted(_ value: Bool) {
        guard systemInterrupted != value else { return }
        systemInterrupted = value
        if value { cancelAudioPreparation() }
    }

    func ownsScene(_ owner: UUID) -> Bool { sceneOwner == owner }

    func updateScene(active: Bool, enabled: Bool, background: Bool = false, owner: UUID) {
        if active && enabled {
            sceneOwner = owner
        } else if sceneOwner != owner {
            return
        }
        self.active = active
        self.enabled = enabled
        if !enabled || background {
            sceneOwner = nil
            cancelAudioPreparation()
            showsPermissionGuide = false
            if background { engine?.cancelCommand() }
        } else if !active {
            // An OS permission prompt can briefly make the scene inactive.
            if authorizationTask == nil { stopCapture() }
        } else if pendingAuthorizedTake {
            pendingAuthorizedTake = false
            startCapture()
        }
    }

    func primaryAction() {
        guard let engine, canUsePrimaryAction else { return }
        if engine.commandBusy {
            engine.cancelCommand()
            return
        }
        if phase == .listening {
            engine.speech.finishActiveCommandCapture()
            return
        }
        guard engine.commandConfirmation == nil else { return }
        clearFeedback()
        if phase == .typing { draft = ""; phase = .idle }
        guard !audioSuspended, !systemInterrupted else {
            showTyping(message: "Microphone is busy")
            return
        }
        switch engine.speech.commandPermission {
        case .authorized: startCapture()
        case .needsConsent: showsPermissionGuide = true
        case let permission: showPermissionFallback(permission)
        }
    }

    func continuePermissionGuide() {
        guard let engine, authorizationTask == nil else { return }
        showsPermissionGuide = false
        phase = .requesting
        authorizationTask = Task { [weak self, weak engine] in
            guard let engine else { return }
            let permission = await engine.speech.requestCommandPermissions()
            guard let self, !Task.isCancelled else { return }
            self.authorizationTask = nil
            if permission == .authorized {
                if self.active {
                    self.startCapture()
                } else {
                    self.pendingAuthorizedTake = true
                }
            } else {
                self.showPermissionFallback(permission)
            }
        }
    }

    func dismissPermissionGuide() {
        showsPermissionGuide = false
    }

    public func openTyping() {
        guard enabled, engine?.commandBusy != true, engine?.commandConfirmation == nil else { return }
        if phase == .typing { return }
        showTyping()
    }

    func dismissTyping() {
        guard phase == .typing else { return }
        phase = .idle
        draft = ""
        message = nil
        offersSettings = false
    }

    func submitDraft() {
        guard phase == .typing, let engine, !engine.commandBusy else { return }
        let command = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        draft = ""
        phase = .idle
        engine.submitCommand(command)
    }

    func dismissFeedback() {
        clearFeedback()
    }

    func closeComposer() {
        showsPermissionGuide = false
        if phase == .typing { dismissTyping() }
    }

    func commandWillRun() {
        stopCapture()
        if phase == .typing { phase = .idle }
        clearFeedback()
        showsResults = true
    }

    func commandDidFinish() {
        fadeTask?.cancel()
        if engine?.commandProgress?.results.isEmpty == false {
            showsResults = true
        } else {
            message = engine?.lastStatusSummary
        }
        if blocked == nil && engine?.commandConfirmation == nil {
            expireFeedback()
        }
    }

    private var canCapture: Bool {
        active && enabled && !audioSuspended && !systemInterrupted &&
            engine?.commandBusy != true && engine?.commandConfirmation == nil
    }

    private func startCapture() {
        guard canCapture, let engine else {
            if phase == .requesting { phase = .idle }
            return
        }
        stopCapture()
        if let previous = Self.microphoneOwner, previous !== self {
            previous.stopCapture()
        }
        Self.microphoneOwner = self
        phase = .requesting
        let id = UUID()
        captureID = id
        captureContext = engine.commandContext?()
        captureTask = Task { [weak self, weak engine] in
            guard let self, let engine, self.captureID == id else { return }
            let started = await engine.speech.startCommandCapture { [weak self] event in
                self?.receive(event, id: id)
            }
            guard self.captureID == id, !Task.isCancelled else { return }
            self.captureTask = nil
            if started {
                self.phase = .listening
            } else {
                self.stopCapture()
                let permission = engine.speech.commandPermission
                if permission == .authorized {
                    self.showTyping(message: engine.speech.authorizationSummary)
                } else {
                    self.showPermissionFallback(permission)
                }
            }
        }
    }

    private func receive(_ event: DirectiveCaptureEvent, id: UUID) {
        guard captureID == id, let engine else { return }
        switch event {
        case .finalizing:
            phase = .finalizing
        case .finished(let text, let mayExecute):
            let matches = captureContext == engine.commandContext?()
            stopCapture()
            if !matches {
                showTyping(message: "The original target changed", text: text)
            } else if mayExecute && canCapture {
                engine.submitSpokenCommand(text)
            } else if !text.isEmpty {
                showTyping(message: "Review what we heard", text: text)
            } else {
                message = "No speech heard"
                expireFeedback()
            }
        case .interrupted:
            let wasTakingCommand = phase == .listening
            stopCapture()
            if wasTakingCommand { showTyping(message: "Listening interrupted") }
        case .failed(let failure):
            stopCapture()
            #if os(macOS)
            if failure == .dictationDisabled {
                showTyping(message: "Turn on Dictation in Keyboard settings", settings: true)
                opensDictationSettings = true
                return
            }
            #endif
            showTyping(message: "On-device speech is unavailable")
        }
    }

    private func showPermissionFallback(_ permission: DirectiveSpeechPermission) {
        switch permission {
        case .denied: showTyping(message: "Allow microphone and speech in Settings", settings: true)
        case .restricted: showTyping(message: "Microphone or speech access is restricted")
        case .unavailable: showTyping(message: "On-device speech is unavailable")
        default: showTyping(message: "Microphone and speech access are needed")
        }
    }

    private func showTyping(message: String? = nil, text: String = "", settings: Bool = false) {
        cancelAudioPreparation()
        clearFeedback()
        showsPermissionGuide = false
        phase = .typing
        draft = text
        self.message = message
        offersSettings = settings
    }

    private func cancelAudioPreparation() {
        authorizationTask?.cancel()
        authorizationTask = nil
        pendingAuthorizedTake = false
        stopCapture()
    }

    private func stopCapture() {
        captureTask?.cancel()
        captureTask = nil
        if captureID != nil {
            captureID = nil
            engine?.speech.stop(commit: false)
        }
        if Self.microphoneOwner === self { Self.microphoneOwner = nil }
        switch phase {
        case .requesting, .listening, .finalizing: phase = .idle
        case .idle, .typing: break
        }
    }

    private func clearFeedback() {
        fadeTask?.cancel()
        fadeTask = nil
        showsResults = false
        message = nil
        offersSettings = false
        opensDictationSettings = false
    }

    private func expireFeedback() {
        fadeTask?.cancel()
        fadeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.clearFeedback()
        }
    }
}
