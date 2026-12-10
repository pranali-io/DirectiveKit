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
    private var silenceTimer: Task<Void, Never>?

    public init() {}

    public func start() async -> Bool {
        if isListening || activeSessionID != nil {
            stop(commit: false)
        }
        #if canImport(Speech) && canImport(AVFoundation)
        let sessionID = UUID()
        activeSessionID = sessionID

        let auth = await Self.requestSpeechAuthorizationNonisolated()
        guard activeSessionID == sessionID else { return false }
        authorizationSummary = auth ? "Authorized" : "Denied"
        DirectiveTelemetry.shared.emit(.permissionObserved(kind: "speech", status: auth ? "authorized" : "denied"))
        guard auth else {
            activeSessionID = nil
            return false
        }

        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
            try session.setActive(true)
        } catch {
            authorizationSummary = "Audio session unavailable"
            DirectiveTelemetry.shared.emit(.fault(stage: "audio_session_activate", errorCode: "audio_engine_failed", brainKind: nil))
            teardown(sessionID: sessionID, dispatch: false)
            return false
        }
        #endif

        let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
        guard let rec, rec.isAvailable else {
            authorizationSummary = "Speech recognizer unavailable"
            DirectiveTelemetry.shared.emit(.fault(stage: "speech_recognizer_init", errorCode: "directive_speech_failed", brainKind: nil))
            teardown(sessionID: sessionID, dispatch: false)
            return false
        }
        recognizer = rec

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if preferOnDevice && rec.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        liveTranscript = ""

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        Self.installAudioTapNonisolated(on: inputNode, format: format, request: request)
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            authorizationSummary = "Microphone start failed"
            DirectiveTelemetry.shared.emit(.fault(stage: "audio_engine_start", errorCode: "audio_engine_failed", brainKind: nil))
            teardown(sessionID: sessionID, dispatch: false)
            return false
        }

        isListening = true
        DirectiveTelemetry.shared.emit(.captureStarted(inputMode: String(describing: listeningMode)))
        recognitionTask = rec.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let errCode: Int? = (error as NSError?)?.code
            Task { @MainActor [weak self] in
                guard let self, self.activeSessionID == sessionID else { return }
                if let text {
                    self.liveTranscript = text
                    self.onPartialUtterance?(text)
                    self.armSilenceFinalize(sessionID: sessionID)
                }
                if let errCode, !isFinal {
                    DirectiveTelemetry.shared.emit(.fault(stage: "speech_recognition_task_\(errCode)", errorCode: "directive_speech_failed", brainKind: nil))
                }
                if isFinal || errCode != nil {
                    self.teardown(sessionID: sessionID, dispatch: isFinal)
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
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        #endif
        let finalText = liveTranscript
        liveTranscript = ""
        isListening = false
        if dispatch, let filtered = filterForListeningMode(finalText) {
            onFinalUtterance?(filtered)
        }
    }

    #if canImport(Speech) && canImport(AVFoundation)
    private nonisolated static func installAudioTapNonisolated(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        request: SFSpeechAudioBufferRecognitionRequest
    ) {
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            request?.append(buffer)
        }
    }

    private nonisolated static func requestSpeechAuthorizationNonisolated() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { result in
                cont.resume(returning: result == .authorized)
            }
        }
    }
    #endif
}
