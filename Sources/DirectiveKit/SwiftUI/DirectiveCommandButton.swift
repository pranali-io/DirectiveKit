import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A single toolbar entry point for speaking, typing and reviewing an ordered command.
public struct DirectiveCommandButton: View {
    private let engine: DirectiveEngine
    private let suggestion: String?
    private let showSuggestionInToolbar: Bool

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presented = false
    @State private var openingCapture = false
    @State private var finalizingCapture = false
    @State private var draft = ""
    @State private var speechError: String?
    @State private var captureContext: String?

    public init(engine: DirectiveEngine, suggestion: String? = nil, showSuggestionInToolbar: Bool = false) {
        self.engine = engine
        self.suggestion = suggestion
        self.showSuggestionInToolbar = showSuggestionInToolbar
    }

    public var body: some View {
        toolbarButton
            .popover(isPresented: $presented, arrowEdge: .top) { panelContent }
            .onChange(of: presented) { _, active in
                if !active { endCapture(commit: false) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == ScenePhase.background {
                    endCapture(commit: false)
                    engine.cancelCommand()
                }
            }
            .onChange(of: engine.commandPanelCloseCount) { _, _ in presented = false }
            .onChange(of: engine.speech.finalTranscript) { _, final in
                if !final.isEmpty {
                    if engine.commandContext?() == captureContext {
                        draft = final
                    } else {
                        speechError = "The original target changed"
                    }
                }
            }
    }

    private var toolbarButton: some View {
        Button {
            presented.toggle()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: engine.commandBusy ? "ellipsis.circle" : "waveform")
                    .font(.body.weight(.medium))
                if showSuggestionInToolbar, let suggestion {
                    Text(suggestion)
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(.secondary)
                }
            }
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .help(suggestion ?? "Voice Commands")
        .accessibilityLabel("Voice Commands")
        .accessibilityHint(suggestion ?? "Speak or type a command")
        .accessibilityIdentifier("directive.command")
    }

    private var panelContent: some View {
        ScrollView {
            commandPanel
                .padding(18)
        }
        #if os(iOS)
        .frame(idealWidth: 310, maxWidth: 380, maxHeight: 420)
        .presentationCompactAdaptation(.popover)
        #else
        .frame(width: 355)
        .frame(maxHeight: 380)
        #endif
    }

    private var commandPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let suggestion, draft.isEmpty, !engine.commandBusy, !engine.speech.isListening {
                Button {
                    draft = suggestion
                } label: {
                    Label(suggestion, systemImage: "text.bubble")
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityHint("Fills in an example command")
                .accessibilityIdentifier("directive.suggestion")
            }

            if finalizingCapture {
                ProgressView("Transcribing")
            } else if engine.speech.isListening {
                HStack(spacing: 10) {
                    waveform
                    Text("Listening").font(.subheadline.weight(.medium))
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Listening")
                if !engine.speech.liveTranscript.isEmpty {
                    Text(engine.speech.liveTranscript).textSelection(.enabled)
                }
                HStack {
                    Button("Cancel") { endCapture(commit: false) }
                        .accessibilityIdentifier("directive.cancel")
                    Spacer()
                    Button("Finish") { endCapture(commit: true) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("directive.finish")
                }
            } else {
                TextField("Speak or type a command", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .accessibilityIdentifier("directive.input")
                    .disabled(engine.commandBusy)
                    .onSubmit(runDraft)

                HStack {
                    Button {
                        openCapture()
                    } label: {
                        Label("Speak", systemImage: "mic")
                    }
                    .disabled(openingCapture || engine.commandBusy)
                    .accessibilityIdentifier("directive.speak")
                    Spacer()
                    if engine.commandBusy {
                        Button("Stop") { engine.cancelCommand() }
                            .accessibilityIdentifier("directive.cancel")
                    } else {
                        Button("Run", action: runDraft)
                            .buttonStyle(.borderedProminent)
                            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("directive.run")
                    }
                }
            }

            if let speechError {
                Text(speechError).font(.footnote).foregroundStyle(.secondary)
                #if os(iOS)
                if speechError == "Allow microphone and speech recognition in Settings",
                   let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("Open Settings") { openURL(url) }
                }
                #endif
            }
            if let progress = engine.commandProgress {
                report(progress)
            } else if engine.commandBusy {
                ProgressView("Preparing")
            }
        }
        #if os(iOS)
        .buttonStyle(.bordered)
        .controlSize(.large)
        #endif
    }

    private var waveform: some View {
        HStack(spacing: 3) {
            ForEach(Array([0.30, 0.58, 0.85, 1, 0.72, 0.49, 0.25].enumerated()), id: \.offset) { _, weight in
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 3, height: 4 + 24 * weight * (reduceMotion ? 0.4 : engine.speech.inputLevel))
            }
        }
        .frame(height: 28)
        .accessibilityHidden(true)
    }

    private func report(_ progress: DirectiveJourneyProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let step = progress.activeStep {
                ProgressView(step)
                    .controlSize(.small)
            }
            ForEach(progress.results) { result in
                Label(result.spokenSummary, systemImage: result.status == .executed ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.subheadline)
            }
            if !engine.commandBusy, progress.results.count < progress.totalSteps {
                Text("\(progress.totalSteps - progress.results.count) remaining")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if engine.commandConfirmation != nil {
                HStack {
                    Button("Cancel") { engine.dismissCommandConfirmation() }
                    Button("Confirm step") {
                        Task { await engine.confirmCommandStep() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .disabled(engine.commandBusy)
            }
        }
        .accessibilityIdentifier("directive.progress")
    }

    private func runDraft() {
        guard !engine.commandBusy else { return }
        speechError = nil
        engine.submitCommand(draft)
    }

    private func openCapture() {
        guard !openingCapture else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil,
              Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
            speechError = "Speech is unavailable in this build. You can type a command."
            return
        }
        speechError = nil
        openingCapture = true
        captureContext = engine.commandContext?()
        engine.speech.automaticallyFinishesOnSilence = false
        Task { @MainActor in
            defer { openingCapture = false }
            let started = await engine.speech.start(requireOnDevice: true)
            if !started, presented {
                speechError = engine.speech.authorizationSummary
            }
        }
    }

    private func endCapture(commit: Bool) {
        guard engine.speech.isListening || openingCapture || finalizingCapture else { return }
        guard commit else {
            engine.speech.stop(commit: false)
            engine.speech.automaticallyFinishesOnSilence = true
            return
        }
        guard !finalizingCapture else { return }
        finalizingCapture = true
        Task { @MainActor in
            defer {
                finalizingCapture = false
                engine.speech.automaticallyFinishesOnSilence = true
            }
            let transcript = await engine.speech.finish()
            guard presented else { return }
            guard engine.commandContext?() == captureContext else {
                speechError = "The original target changed"
                return
            }
            if transcript.isEmpty {
                speechError = "No speech heard"
            } else {
                draft = transcript
                runDraft()
            }
        }
    }
}
