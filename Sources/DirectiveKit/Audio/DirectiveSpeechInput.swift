import Foundation
import Observation
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(Speech)
import Speech
#endif

/// Short, eyes-up audio confirmation suitable for AirPods / stage headsets.
/// Speaks brief 2-3 word readbacks ("α1, 2000") ONLY after real confirmation.
@MainActor @Observable public final class DirectiveVoiceFeedback {
    public var whisperEnabled = true
    public var rate: Float = 0.56
    public var isSpeaking: Bool {
        #if canImport(AVFoundation)
        synthesizer.isSpeaking
        #else
        false
        #endif
    }
    #if canImport(AVFoundation)
    private let synthesizer = AVSpeechSynthesizer()
    #endif

    public init() {}

    public func announce(_ text: String, success: Bool) {
        guard whisperEnabled, !text.isEmpty else { return }
        #if canImport(AVFoundation)
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = rate
        utterance.volume = success ? 0.55 : 0.72
        utterance.pitchMultiplier = success ? 1.02 : 0.85
        synthesizer.speak(utterance)
        #endif
    }

    public func stop() {
        #if canImport(AVFoundation)
        synthesizer.stopSpeaking(at: .immediate)
        #endif
    }
}

public enum DirectiveSpeechPermission: Sendable, Equatable {
    case authorized, needsConsent, denied, restricted, unavailable
}

enum DirectiveCaptureEvent {
    case wakeDetected
    case finalizing
    case finished(text: String, mayExecute: Bool)
    case renewWakeMonitor
    case interrupted
    case failed(DirectiveCaptureFailure)
}

enum DirectiveCaptureFailure: Sendable {
    case dictationDisabled, noSpeech, unavailable
}

/// Live microphone / AirPods speech recognizer supporting Push-to-Talk, Wake-Word Armed,
/// and Open Brief Dictation modes with on-device recognition preferred when offline.
/// Uses nonisolated callback helpers so real-time audio taps and Speech authorization
/// never trigger Swift 6 main-actor executor traps.
@MainActor @Observable public final class DirectiveSpeechInput {
    public private(set) var isListening = false
    public private(set) var liveTranscript = ""
    public private(set) var finalTranscript = ""
    public private(set) var inputLevel: Double = 0
    public var automaticallyFinishesOnSilence = true
    /// Disable when a host owns the shared AVAudioSession, such as a timecode generator.
    public var managesAudioSession = true
    public private(set) var authorizationSummary = "Not requested"
    public var listeningMode: DirectiveListeningMode = .pushToTalk
    public var wakeWords: [String] = ["commander", "camera", "deck"]
    public var preferOnDevice = true

    public var onFinalUtterance: (@MainActor (String) -> Void)?
    public var onPartialUtterance: (@MainActor (String) -> Void)?

    #if canImport(Speech) && canImport(AVFoundation)
    private var recognizer: SFSpeechRecognizer?
    private var audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    #endif
    private var activeSessionID: UUID?
    private var hasAudioTap = false
    private var activatedAudioSession = false
    private var silenceTimer: Task<Void, Never>?
    private var finishContinuation: CheckedContinuation<String, Never>?
    private var commandEvent: (@MainActor (DirectiveCaptureEvent) -> Void)?
    private var wakeMonitor = false
    private var wakeDetected = false
    private var commandFinalizing = false
    private var commandTranscript = ""
    private var commandEndpoint = DirectiveSpeechEndpoint()
    private var commandStarted = ContinuousClock.now
    private var lastMeterUpdate = ContinuousClock.now
    #if os(iOS)
    private var priorAudioCategory: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    #endif
    #if canImport(AVFoundation)
    private var configurationObserver: (any NSObjectProtocol)?
    #endif

    public init() {}

    public var commandPermission: DirectiveSpeechPermission {
        #if canImport(Speech) && canImport(AVFoundation)
        guard Self.canCaptureAudio,
              Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil,
              Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
            return .unavailable
        }
        let speech = SFSpeechRecognizer.authorizationStatus()
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        if speech == .restricted || microphone == .restricted { return .restricted }
        if speech == .denied || microphone == .denied { return .denied }
        if speech == .notDetermined || microphone == .notDetermined { return .needsConsent }
        return speech == .authorized && microphone == .authorized ? .authorized : .unavailable
        #else
        return .unavailable
        #endif
    }

    func requestCommandPermissions() async -> DirectiveSpeechPermission {
        #if canImport(Speech) && canImport(AVFoundation)
        guard commandPermission == .needsConsent else { return commandPermission }
        if await Self.requestSpeechAuthorizationNonisolated() == .authorized, !Task.isCancelled,
           AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            _ = await Self.requestMicrophoneAuthorization()
        }
        #endif
        return commandPermission
    }

    func startCommandCapture(
        wake: Bool, onEvent: @escaping @MainActor (DirectiveCaptureEvent) -> Void
    ) async -> Bool {
        guard commandPermission == .authorized else { return false }
        return await start(requireOnDevice: true, wake: wake, onEvent: onEvent)
    }

    public func start(requireOnDevice: Bool = false) async -> Bool {
        await start(requireOnDevice: requireOnDevice, wake: false, onEvent: nil)
    }

    private func start(
        requireOnDevice: Bool, wake: Bool, onEvent: (@MainActor (DirectiveCaptureEvent) -> Void)?
    ) async -> Bool {
        if isListening || activeSessionID != nil {
            stop(commit: false)
        }
        #if canImport(Speech) && canImport(AVFoundation)
        let sessionID = UUID()
        activeSessionID = sessionID
        commandEvent = onEvent
        wakeMonitor = wake
        wakeDetected = false
        commandFinalizing = false
        commandTranscript = ""
        commandEndpoint = DirectiveSpeechEndpoint()
        liveTranscript = ""
        finalTranscript = ""
        inputLevel = 0

        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            return reject(.microphonePurposeMissing, "Microphone access is unavailable in this build", sessionID: sessionID)
        }
        guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
            return reject(.speechPurposeMissing, "Speech is unavailable in this build", sessionID: sessionID)
        }
        guard Self.canCaptureAudio else {
            return reject(.captureUnsupportedOnSimulator, "This simulator uses typed commands", sessionID: sessionID)
        }

        let speechStatus = onEvent == nil ? await Self.requestSpeechAuthorizationNonisolated() : SFSpeechRecognizer.authorizationStatus()
        guard activeSessionID == sessionID else { return false }
        switch speechStatus {
        case .authorized:
            DirectiveTelemetry.shared.emit(.permissionObserved(kind: "speech", status: "authorized"))
            break
        case .denied:
            DirectiveTelemetry.shared.emit(.permissionObserved(kind: "speech", status: "denied"))
            return reject(.speechPermissionDenied, "Allow microphone and speech recognition in Settings", sessionID: sessionID)
        case .restricted:
            DirectiveTelemetry.shared.emit(.permissionObserved(kind: "speech", status: "restricted"))
            return reject(.speechPermissionRestricted, "Speech recognition is restricted", sessionID: sessionID)
        default:
            DirectiveTelemetry.shared.emit(.permissionObserved(kind: "speech", status: "not_determined"))
            return reject(.speechPermissionUnavailable, "Speech permission is unavailable", sessionID: sessionID)
        }

        let microphoneAllowed = onEvent == nil ? await Self.requestMicrophoneAuthorization() :
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        guard activeSessionID == sessionID else { return false }
        DirectiveTelemetry.shared.emit(.permissionObserved(kind: "microphone", status: microphoneAllowed ? "authorized" : "denied"))
        guard microphoneAllowed else {
            return reject(.microphonePermissionDenied, "Allow microphone and speech recognition in Settings", sessionID: sessionID)
        }
        authorizationSummary = "Authorized"

        #if os(iOS)
        do {
            if managesAudioSession {
                let session = AVAudioSession.sharedInstance()
                priorAudioCategory = (session.category, session.mode, session.categoryOptions)
                try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
                try session.setActive(true)
                activatedAudioSession = true
            }
        } catch {
            DirectiveTelemetry.shared.emit(.fault(stage: "audio_session_activate", errorCode: "audio_engine_failed", brainKind: nil))
            return reject(.audioSessionActivationFailed, "Audio session unavailable", sessionID: sessionID)
        }
        #endif

        let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
        guard let rec, rec.isAvailable else {
            DirectiveTelemetry.shared.emit(.fault(stage: "speech_recognizer_init", errorCode: "directive_speech_failed", brainKind: nil))
            return reject(.speechServiceUnavailable, "Speech recognizer unavailable", sessionID: sessionID)
        }
        guard !requireOnDevice || rec.supportsOnDeviceRecognition else {
            return reject(.onDeviceSpeechUnavailable, "On-device speech is unavailable. You can type a command.", sessionID: sessionID)
        }
        recognizer = rec

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if requireOnDevice || (preferOnDevice && rec.supportsOnDeviceRecognition) {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        liveTranscript = ""

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            return reject(.microphoneInputUnavailable, "No microphone input", sessionID: sessionID)
        }
        Self.installAudioTapNonisolated(on: inputNode, format: format, request: request) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                if self.commandEvent != nil {
                    guard !self.commandFinalizing else { return }
                    let now = ContinuousClock.now
                    self.commandEndpoint.heardAudio(level: level, at: self.commandStarted.duration(to: now))
                    if self.lastMeterUpdate.duration(to: now) >= .milliseconds(60) {
                        self.inputLevel += (level - self.inputLevel) * (level > self.inputLevel ? 0.7 : 0.4)
                        self.lastMeterUpdate = now
                    }
                } else {
                    self.inputLevel = level
                }
            }
        }
        hasAudioTap = true
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            DirectiveTelemetry.shared.emit(.fault(stage: "audio_engine_start", errorCode: "audio_engine_failed", brainKind: nil))
            return reject(.audioEngineStartFailed, "Microphone start failed", sessionID: sessionID)
        }

        isListening = true
        if !wake {
            DirectiveTelemetry.shared.emit(.captureStarted(inputMode: onEvent == nil && listeningMode == .briefDictation ? "brief_dictation" : "voice"))
        }
        commandStarted = .now
        lastMeterUpdate = commandStarted
        recognitionTask = rec.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let failure = error.map(Self.classifyCommandFailure)
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                if self.commandEvent != nil {
                    self.receiveCommandResult(text, isFinal: isFinal, failure: failure, sessionID: sessionID)
                    return
                }
                if let text {
                    self.liveTranscript = text
                    self.onPartialUtterance?(text)
                    if self.automaticallyFinishesOnSilence {
                        self.armSilenceFinalize(sessionID: sessionID)
                    }
                }
                if isFinal || failure != nil {
                    if failure != nil {
                        DirectiveTelemetry.shared.emit(.fault(stage: "speech_recognition_task", errorCode: "directive_speech_failed", brainKind: nil))
                        DirectiveDiagnostics.record(.transcriptionFailed)
                        if text == nil { self.authorizationSummary = "Speech recognition ended" }
                    }
                    self.teardown(sessionID: sessionID, dispatch: isFinal || self.finishContinuation != nil)
                }
            }
        }
        if onEvent != nil {
            if !wake { DirectiveDiagnostics.checkpoint(.listeningStarted) }
            configurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.activeSessionID == sessionID, !self.commandFinalizing else { return }
                    let event = self.commandEvent
                    self.teardown(sessionID: sessionID, dispatch: false)
                    event?(.interrupted)
                }
            }
            watchCommandEndpoint(sessionID: sessionID)
        }
        return true
        #else
        return false
        #endif
    }

    public func stop(commit: Bool = true) {
        guard let sessionID = activeSessionID else { return }
        teardown(sessionID: sessionID, dispatch: commit)
    }

    /// Asks the recognizer to finish buffering before using its final transcript.
    public func finish() async -> String {
        guard let sessionID = activeSessionID, isListening, finishContinuation == nil else { return finalTranscript }
        #if canImport(Speech) && canImport(AVFoundation)
        guard let request = recognitionRequest else { return "" }
        return await withCheckedContinuation { continuation in
            finishContinuation = continuation
            stopAudioInput()
            request.endAudio()
            recognitionTask?.finish()
            silenceTimer?.cancel()
            silenceTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                guard let self, self.activeSessionID == sessionID else { return }
                DirectiveDiagnostics.record(.transcriptionFinalizeTimedOut)
                self.teardown(sessionID: sessionID, dispatch: true)
            }
        }
        #else
        return ""
        #endif
    }

    private func receiveCommandResult(_ text: String?, isFinal: Bool, failure: DirectiveCaptureFailure?, sessionID: UUID) {
        if let text {
            commandTranscript = text
            if wakeMonitor, !wakeDetected, DirectiveSpeechEndpoint.commandAfterWakePhrase(text) != nil {
                wakeDetected = true
                commandStarted = .now
                commandEndpoint = DirectiveSpeechEndpoint()
                DirectiveTelemetry.shared.emit(.captureStarted(inputMode: "voice"))
                DirectiveDiagnostics.checkpoint(.listeningStarted)
                commandEvent?(.wakeDetected)
            }
            if !commandFinalizing {
                commandEndpoint.heardTranscript(textForCommand ?? "", at: commandStarted.duration(to: .now))
            }
        }
        guard isFinal || failure != nil else { return }
        if let failure, !isFinal, failure != .noSpeech {
            DirectiveDiagnostics.record(.transcriptionFailed)
            if !wakeMonitor || wakeDetected, let draft = textForCommand, !draft.isEmpty {
                finishCommandCapture(sessionID: sessionID, mayExecute: false)
            } else {
                completeCommandCapture(sessionID: sessionID, event: .failed(failure))
            }
            return
        }
        if wakeMonitor && !wakeDetected {
            completeCommandCapture(sessionID: sessionID, event: .renewWakeMonitor)
            return
        }
        finishCommandCapture(sessionID: sessionID, mayExecute: isFinal && failure == nil && commandFinalizing)
    }

    private nonisolated static func classifyCommandFailure(_ error: any Error) -> DirectiveCaptureFailure {
        let error = error as NSError
        return switch (error.domain, error.code) {
        case ("kLSRErrorDomain", 201): .dictationDisabled
        case ("kAFAssistantErrorDomain", 1110): .noSpeech
        default: .unavailable
        }
    }

    private var textForCommand: String? {
        if wakeDetected { return DirectiveSpeechEndpoint.commandAfterWakePhrase(commandTranscript) }
        return commandTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func watchCommandEndpoint(sessionID: UUID) {
        silenceTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, self.activeSessionID == sessionID else { return }
                let elapsed = self.commandStarted.duration(to: .now)
                if self.wakeMonitor && !self.wakeDetected {
                    if elapsed >= .seconds(45) || (!self.commandTranscript.isEmpty &&
                        self.commandEndpoint.decision(at: elapsed) != .wait) {
                        self.completeCommandCapture(sessionID: sessionID, event: .renewWakeMonitor)
                        return
                    }
                    continue
                }
                switch self.commandEndpoint.decision(at: elapsed) {
                case .wait:
                    continue
                case .finalize:
                    self.requestCommandFinalization(sessionID: sessionID)
                case .review:
                    self.finishCommandCapture(sessionID: sessionID, mayExecute: false)
                }
                return
            }
        }
    }

    private func requestCommandFinalization(sessionID: UUID) {
        #if canImport(Speech) && canImport(AVFoundation)
        commandFinalizing = true
        DirectiveDiagnostics.checkpoint(.finalizationRequested)
        commandEvent?(.finalizing)
        stopAudioInput()
        recognitionRequest?.endAudio()
        recognitionTask?.finish()
        silenceTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.activeSessionID == sessionID else { return }
            DirectiveDiagnostics.record(.transcriptionFinalizeTimedOut)
            self.finishCommandCapture(sessionID: sessionID, mayExecute: false)
        }
        #endif
    }

    private func finishCommandCapture(sessionID: UUID, mayExecute: Bool) {
        let text = textForCommand ?? ""
        let final = mayExecute && !text.isEmpty && !DirectiveSpeechEndpoint.expectsContinuation(text)
        if final {
            DirectiveDiagnostics.checkpoint(.transcriptionCompleted)
        } else if text.isEmpty {
            DirectiveDiagnostics.record(.noSpeechHeard)
        } else {
            DirectiveDiagnostics.checkpoint(.transcriptionNeedsReview)
        }
        completeCommandCapture(sessionID: sessionID, event: .finished(text: text, mayExecute: final))
    }

    private func completeCommandCapture(sessionID: UUID, event: DirectiveCaptureEvent) {
        let notify = commandEvent
        teardown(sessionID: sessionID, dispatch: false)
        notify?(event)
    }

    /// Strips configured wake words when in `.wakeWord` mode; returns nil if wake word was not spoken.
    public func filterForListeningMode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch listeningMode {
        case .pushToTalk, .briefDictation:
            return trimmed
        case .wakeWord:
            let lower = trimmed.lowercased()
            for wake in wakeWords {
                let w = wake.lowercased()
                if let range = lower.range(of: "\\b\(NSRegularExpression.escapedPattern(for: w))\\b", options: .regularExpression) {
                    let afterIdx = trimmed.index(trimmed.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: range.upperBound))
                    let rest = String(trimmed[afterIdx...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                    return rest.isEmpty ? nil : rest
                }
            }
            return nil
        }
    }

    private func armSilenceFinalize(sessionID: UUID) {
        silenceTimer?.cancel()
        let pause: Duration = listeningMode == .briefDictation ? .seconds(2.8) : .milliseconds(900)
        silenceTimer = Task { [weak self] in
            do { try await Task.sleep(for: pause) } catch { return }
            guard let self, self.activeSessionID == sessionID, self.isListening else { return }
            self.teardown(sessionID: sessionID, dispatch: true)
        }
    }

    private func teardown(sessionID: UUID, dispatch: Bool) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        silenceTimer?.cancel(); silenceTimer = nil
        commandEvent = nil
        commandTranscript = ""
        #if canImport(Speech) && canImport(AVFoundation)
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        stopAudioInput()
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        #if os(iOS)
        if activatedAudioSession {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                DirectiveDiagnostics.record(.audioSessionDeactivationFailed)
            }
            activatedAudioSession = false
        }
        if let (category, mode, options) = priorAudioCategory {
            try? AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
            priorAudioCategory = nil
        }
        #endif
        #endif
        let finalText = liveTranscript
        liveTranscript = ""
        isListening = false
        inputLevel = 0
        if dispatch, let filtered = filterForListeningMode(finalText) {
            finalTranscript = filtered
            if automaticallyFinishesOnSilence && finishContinuation == nil { onFinalUtterance?(filtered) }
        } else if dispatch && finalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DirectiveDiagnostics.record(.noSpeechHeard)
        }
        let continuation = finishContinuation
        finishContinuation = nil
        continuation?.resume(returning: dispatch ? finalTranscript : "")
    }

    private func reject(_ reason: DirectiveDiagnosticReason, _ message: String, sessionID: UUID) -> Bool {
        DirectiveDiagnostics.record(reason)
        authorizationSummary = message
        teardown(sessionID: sessionID, dispatch: false)
        return false
    }

    private static var canCaptureAudio: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    #if canImport(Speech) && canImport(AVFoundation)
    private func stopAudioInput() {
        if audioEngine.isRunning { audioEngine.stop() }
        if hasAudioTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            hasAudioTap = false
        }
    }

    private nonisolated static func installAudioTapNonisolated(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest, onLevel: @escaping @Sendable (Double) -> Void
    ) {
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            request?.append(buffer)
            guard let samples = buffer.floatChannelData?.pointee, buffer.frameLength > 0 else { return }
            var power: Float = 0
            for i in 0..<Int(buffer.frameLength) {
                power += samples[i] * samples[i]
            }
            let rms = sqrt(power / Float(buffer.frameLength))
            onLevel(min(1, Double(rms) * 8))
        }
    }

    private nonisolated static func requestMicrophoneAuthorization() async -> Bool {
        #if os(iOS)
        await AVAudioApplication.requestRecordPermission()
        #else
        await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    private nonisolated static func requestSpeechAuthorizationNonisolated() async -> SFSpeechRecognizerAuthorizationStatus {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status != .notDetermined { return status }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { result in
                cont.resume(returning: result)
            }
        }
    }
    #endif
}
