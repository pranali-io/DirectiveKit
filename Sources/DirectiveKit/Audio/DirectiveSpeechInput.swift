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

    public init() {}

    public func start(requireOnDevice: Bool = false) async -> Bool {
        if isListening || activeSessionID != nil {
            stop(commit: false)
        }
        #if canImport(Speech) && canImport(AVFoundation)
        let sessionID = UUID()
        activeSessionID = sessionID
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

        let speechStatus = await Self.requestSpeechAuthorizationNonisolated()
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

        let microphoneAllowed = await Self.requestMicrophoneAuthorization()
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
                self.inputLevel = level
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
        DirectiveTelemetry.shared.emit(.captureStarted(inputMode: listeningMode == .briefDictation ? "brief_dictation" : "voice"))
        recognitionTask = rec.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let hasError = error != nil
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                if let text {
                    self.liveTranscript = text
                    self.onPartialUtterance?(text)
                    if self.automaticallyFinishesOnSilence {
                        self.armSilenceFinalize(sessionID: sessionID)
                    }
                }
                if isFinal || hasError {
                    if hasError {
                        DirectiveTelemetry.shared.emit(.fault(stage: "speech_recognition_task", errorCode: "directive_speech_failed", brainKind: nil))
                        DirectiveDiagnostics.record(.transcriptionFailed)
                        if text == nil { self.authorizationSummary = "Speech recognition ended" }
                    }
                    self.teardown(sessionID: sessionID, dispatch: isFinal || self.finishContinuation != nil)
                }
            }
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
        #if canImport(Speech) && canImport(AVFoundation)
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
