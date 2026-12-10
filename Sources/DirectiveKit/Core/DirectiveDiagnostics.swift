import Foundation
import OSLog

/// Bounded application diagnostic reason codes for speech, microphone, audio-session, and OS settings handoffs.
/// Carries zero transcripts, file paths, device serials, or raw framework error strings (`OBSERVABILITY-HANDOFF.md`).
public enum DirectiveDiagnosticReason: String, Codable, Sendable, CaseIterable {
    case microphonePurposeMissing = "microphone_purpose_missing"
    case speechPurposeMissing = "speech_purpose_missing"
    case captureUnsupportedOnSimulator = "capture_unsupported_on_simulator"
    case speechPermissionDenied = "speech_permission_denied"
    case speechPermissionRestricted = "speech_permission_restricted"
    case speechPermissionUnavailable = "speech_permission_unavailable"
    case microphonePermissionDenied = "microphone_permission_denied"
    case audioSessionActivationFailed = "audio_session_activation_failed"
    case audioSessionDeactivationFailed = "audio_session_deactivation_failed"
    case speechServiceUnavailable = "speech_service_unavailable"
    case onDeviceSpeechUnavailable = "on_device_speech_unavailable"
    case microphoneInputUnavailable = "microphone_input_unavailable"
    case audioEngineStartFailed = "audio_engine_start_failed"
    case transcriptionFailed = "transcription_failed"
    case transcriptionFinalizeTimedOut = "transcription_finalize_timed_out"
    case noSpeechHeard = "no_speech_heard"
    case listeningStarted = "listening_started"
    case finalizationRequested = "finalization_requested"
    case transcriptionCompleted = "transcription_completed"
    case transcriptionNeedsReview = "transcription_needs_review"
    case appSettingsOpenFailed = "app_settings_open_failed"
}

public enum DirectiveDiagnostics {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "DirectiveKit",
        category: "directive-access"
    )

    public static func record(_ reason: DirectiveDiagnosticReason) {
        logger.warning("reason=\(reason.rawValue, privacy: .public)")
        DirectiveTelemetry.shared.emit(.diagnosticReason(reason))
    }

    static func checkpoint(_ reason: DirectiveDiagnosticReason) {
        logger.notice("reason=\(reason.rawValue, privacy: .public)")
    }
}
