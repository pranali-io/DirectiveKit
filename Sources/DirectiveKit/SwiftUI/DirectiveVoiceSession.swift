import Foundation
import Observation

/// Scene-owned inline command state. The engine owns this state so the control
/// can move between navigation bars without restarting a take or a journey.
@MainActor @Observable public final class DirectiveVoiceSession {
    public enum Phase: Equatable, Sendable {
        case idle, requesting, arming, armed, listening, finalizing, typing
    }

    public private(set) var phase = Phase.idle
    public private(set) var wakeEnabled: Bool
    public private(set) var showsPermissionGuide = false
    public private(set) var message: String?
    public private(set) var offersSettings = false
    var opensDictationSettings = false
    public private(set) var showsResults = false
    public var draft = ""

    private static let wakeKey = "directivekit.foregroundWake.v1"
    private static weak var microphoneOwner: DirectiveVoiceSession?
    private weak var engine: DirectiveEngine?
    private var active = false
    private var enabled = false
    private var sceneOwner: UUID?
    private var audioSuspended = false
    private var systemInterrupted = false
    private var pendingAuthorizedTake = false
    private var captureIssue = false
    private var captureID: UUID?
    private var captureContext: String?
    private var captureTask: Task<Void, Never>?
    private var authorizationTask: Task<Void, Never>?
    private var rearmTask: Task<Void, Never>?
    private var fadeTask: Task<Void, Never>?

    init(engine: DirectiveEngine) {
        self.engine = engine
        wakeEnabled = UserDefaults.standard.bool(forKey: Self.wakeKey)
    }

    public var hasInlineContent: Bool {
        phase != .idle || wakeEnabled || message != nil || showsResults ||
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
        case .arming: return "Starting wake phrase"
        case .armed: return "Wake phrase on"
        case .listening: return "Listening"
        case .finalizing: return "Transcribing"
        case .typing: return nil
        case .idle: return wakeEnabled ? "Wake phrase paused" : nil
        }
    }

    public func setWakeEnabled(_ value: Bool) {
        guard wakeEnabled != value else { return }
        wakeEnabled = value
        UserDefaults.standard.set(value, forKey: Self.wakeKey)
        captureIssue = false
        if value {
            reconsiderWake()
        } else if phase == .armed || phase == .arming {
            stopCapture()
        }
    }

    /// Call synchronously before starting local audio that must own the
    /// microphone/session. The host may aggregate several reasons.
    public func setAudioSuspended(_ value: Bool) {
        guard audioSuspended != value else { return }
        audioSuspended = value
        if value {
            cancelAudioPreparation()
        } else {
            reconsiderWake()
        }
    }

    func setSystemInterrupted(_ value: Bool) {
        guard systemInterrupted != value else { return }
        systemInterrupted = value
        if value {
            cancelAudioPreparation()
        } else {
            captureIssue = false
            reconsiderWake()
        }
    }

    func ownsScene(_ owner: UUID) -> Bool { sceneOwner == owner }

    func updateScene(active: Bool, enabled: Bool, background: Bool = false, owner: UUID) {
        if active && enabled {
            sceneOwner = owner
        } else if sceneOwner != owner {
            return
        }
        let returnedToForeground = active && !self.active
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
            startCapture(wake: false)
        } else {
            if returnedToForeground { captureIssue = false }
            reconsiderWake()
        }
    }

    func primaryAction() {
        guard let engine, canUsePrimaryAction else { return }
        if engine.commandBusy {
            engine.cancelCommand()
            return
        }
        if phase == .listening {
            stopCapture()
            reconsiderWake()
            return
        }
        guard engine.commandConfirmation == nil else { return }
        captureIssue = false
        clearFeedback()
        if phase == .typing { draft = ""; phase = .idle }
        guard !audioSuspended, !systemInterrupted else {
            showTyping(message: "Microphone is busy")
            return
        }
        switch engine.speech.commandPermission {
        case .authorized: startCapture(wake: false)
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
                    self.startCapture(wake: false)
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
        reconsiderWake()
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
        reconsiderWake()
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
        reconsiderWake()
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
        reconsiderWake()
    }

    private var canCapture: Bool {
        active && enabled && !audioSuspended && !systemInterrupted &&
            engine?.commandBusy != true && engine?.commandConfirmation == nil
    }

    private func startCapture(wake: Bool) {
        guard canCapture, let engine else {
            if phase == .requesting { phase = .idle }
            return
        }
        stopCapture()
        if let previous = Self.microphoneOwner, previous !== self {
            if wake { return }
            previous.stopCapture()
        }
        Self.microphoneOwner = self
        phase = wake ? .arming : .requesting
        let id = UUID()
        captureID = id
        captureContext = wake ? nil : engine.commandContext?()
        captureTask = Task { [weak self, weak engine] in
            guard let self, let engine, self.captureID == id else { return }
            let started = await engine.speech.startCommandCapture(wake: wake) { [weak self] event in
                self?.receive(event, id: id)
            }
            guard self.captureID == id, !Task.isCancelled else { return }
            self.captureTask = nil
            if started {
                self.phase = wake ? .armed : .listening
            } else {
                self.stopCapture()
                self.captureIssue = true
                if !wake {
                    let permission = engine.speech.commandPermission
                    if permission == .authorized {
                        self.showTyping(message: engine.speech.authorizationSummary)
                    } else {
                        self.showPermissionFallback(permission)
                    }
                }
            }
        }
    }

    private func receive(_ event: DirectiveCaptureEvent, id: UUID) {
        guard captureID == id, let engine else { return }
        switch event {
        case .wakeDetected:
            guard canCapture else { stopCapture(); return }
            clearFeedback()
            captureContext = engine.commandContext?()
            phase = .listening
        case .finalizing:
            phase = .finalizing
        case .finished(let text, let mayExecute):
            let matches = captureContext == engine.commandContext?()
            stopCapture()
            if !matches {
                showTyping(message: "The original target changed", text: text)
            } else if mayExecute && canCapture {
                engine.submitCommand(text)
            } else if !text.isEmpty {
                showTyping(message: "Review what we heard", text: text)
            } else {
                message = "No speech heard"
                expireFeedback()
                reconsiderWake()
            }
        case .renewWakeMonitor:
            stopCapture()
            reconsiderWake()
        case .interrupted:
            let wasTakingCommand = phase == .listening
            stopCapture()
            if wasTakingCommand { showTyping(message: "Listening interrupted") }
            else { reconsiderWake() }
        case .failed(let failure):
            let wasMonitor = phase == .armed || phase == .arming
            stopCapture()
            captureIssue = true
            guard !wasMonitor else { return }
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

    private func reconsiderWake() {
        rearmTask?.cancel()
        rearmTask = nil
        guard wakeEnabled, canCapture, !captureIssue, phase == .idle, !showsPermissionGuide,
              engine?.speech.commandPermission == .authorized else { return }
        rearmTask = Task { [weak self] in
            do {
                while self?.engine?.feedback.isSpeaking == true {
                    try await Task.sleep(for: .milliseconds(150))
                }
                try await Task.sleep(for: .seconds(2))
            } catch { return }
            guard let self, !Task.isCancelled, self.wakeEnabled, self.phase == .idle else { return }
            self.rearmTask = nil
            self.startCapture(wake: true)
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
        rearmTask?.cancel()
        rearmTask = nil
        captureTask?.cancel()
        captureTask = nil
        if captureID != nil {
            captureID = nil
            engine?.speech.stop(commit: false)
        }
        if Self.microphoneOwner === self { Self.microphoneOwner = nil }
        switch phase {
        case .requesting, .arming, .armed, .listening, .finalizing: phase = .idle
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
