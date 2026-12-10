import SwiftUI
#if os(iOS)
import AVFoundation
import UIKit
#else
import AppKit
#endif

/// A foreground entry point for spoken or typed directives.
public struct DirectiveCommandButton: View {
    private let engine: DirectiveEngine
    private let suggestion: String?
    private let showSuggestionInToolbar: Bool
    private let showsFeedback: Bool
    private let managesSceneLifecycle: Bool

    public init(
        engine: DirectiveEngine, suggestion: String? = nil, showSuggestionInToolbar: Bool = false,
        showsFeedback: Bool = true, managesSceneLifecycle: Bool = true
    ) {
        self.engine = engine
        self.suggestion = suggestion
        self.showSuggestionInToolbar = showSuggestionInToolbar
        self.showsFeedback = showsFeedback
        self.managesSceneLifecycle = managesSceneLifecycle
    }

    public var body: some View {
        if managesSceneLifecycle {
            control.directiveVoiceLifecycle(engine: engine)
        } else {
            control
        }
    }

    private var control: some View {
        HStack(spacing: 5) {
            waveformButton
            if showsFeedback && (engine.voiceSession.hasInlineContent || showSuggestionInToolbar) {
                DirectiveCommandFeedback(engine: engine, idleSuggestion: showSuggestionInToolbar ? suggestion : nil)
            }
        }
    }

    private var waveformButton: some View {
        let session = engine.voiceSession
        let typing = session.phase == .typing
        let label = engine.commandBusy ? "Stop command" :
            session.phase == .listening ? "Stop listening" : typing ? "Voice input" : "Voice commands"
        return Button(action: session.primaryAction) {
            Group {
                if engine.commandBusy {
                    Image(systemName: "stop.fill").font(.caption.weight(.semibold))
                } else {
                    DirectiveWaveform(phase: session.phase, level: engine.speech.inputLevel)
                }
            }
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .frame(minWidth: 26, minHeight: 24)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(session.canUsePrimaryAction ? 1 : 0.6)
        .highPriorityGesture(
            TapGesture(count: 2).exclusively(before: TapGesture()).onEnded { result in
                switch result {
                case .first: session.openTyping()
                case .second: session.primaryAction()
                }
            },
            including: .all
        )
        .help(suggestion ?? "Speak or type a command")
        .accessibilityLabel(label)
        .accessibilityValue(session.statusLabel ?? "")
        .accessibilityHint("Type Command is also available")
        .accessibilityAction(named: Text("Type Command"), session.openTyping)
        .accessibilityIdentifier("directive.command")
        .contextMenu {
            Button("Type Command", systemImage: "keyboard", action: session.openTyping)
        }
    }
}

private struct DirectiveWaveform: View {
    let phase: DirectiveVoiceSession.Phase
    let level: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: 1.6) {
                ForEach(Array([4.0, 8, 12, 16, 12, 8, 4].enumerated()), id: \.offset) { index, height in
                    let live = phase == .listening && !reduceMotion
                    let alternate = index.isMultiple(of: 2)
                    Capsule()
                        .fill(phase == .listening ? Color.accentColor : Color.primary)
                        .frame(width: 1.6, height: height + (live && alternate ? 4 * level : 0))
                        .offset(y: live && alternate ? (index.isMultiple(of: 4) ? -2 : 2) * level : 0)
                }
            }
            .frame(width: 22, height: 21)
            if phase == .armed || phase == .listening {
                Circle().fill(Color.accentColor).frame(width: 4, height: 4)
                    .offset(x: 2)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: level)
        .accessibilityHidden(true)
    }
}

/// Status, readbacks and typed recovery can share the button's row or occupy a
/// separate inline position chosen by the host app.
public struct DirectiveCommandFeedback: View {
    private let engine: DirectiveEngine
    private let maxResults: Int
    private let idleSuggestion: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var textSize
    @FocusState private var inputFocused: Bool
    @State private var emphasized: UUID?

    public init(engine: DirectiveEngine, maxResults: Int = 1, idleSuggestion: String? = nil) {
        self.engine = engine
        self.maxResults = max(1, maxResults)
        self.idleSuggestion = idleSuggestion
    }

    public var body: some View {
        let session = engine.voiceSession
        let progress = engine.commandProgress
        let receipts = session.showsResults ? Array((progress?.results ?? []).filter { $0.status == .executed }.suffix(maxResults)) : []
        VStack(alignment: .leading, spacing: 3) {
            if session.phase == .typing {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    #if os(macOS)
                    DirectiveToolbarCommandField(text: Bindable(session).draft, submit: session.submitDraft)
                    #else
                    TextField("Type a command", text: Bindable(session).draft)
                        .focused($inputFocused)
                        .onSubmit(session.submitDraft)
                        .accessibilityIdentifier("directive.input")
                    #endif
                    Button("Run", systemImage: "arrow.right.circle.fill", action: session.submitDraft)
                        .labelStyle(.iconOnly)
                        .disabled(session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("directive.run")
                    Button("Close text input", systemImage: "xmark", action: session.dismissTyping)
                        .labelStyle(.iconOnly)
                        .keyboardShortcut(.cancelAction)
                }
                .buttonStyle(.plain)
                .task { inputFocused = true }
                if let message = session.message {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                if session.offersSettings {
                    Button("Open Settings", action: openPermissionSettings)
                        .font(.caption)
                }
            } else if let confirmation = engine.commandConfirmation {
                Text(confirmation.spokenSummary).font(.caption)
                HStack(spacing: 10) {
                    Button("Cancel") {
                        engine.dismissCommandConfirmation()
                        session.dismissFeedback()
                    }
                    Button("Confirm step") {
                        Task { await engine.confirmCommandStep() }
                    }
                }
                .font(.caption)
            } else if let blocked = session.blocked {
                Label(blocked.spokenSummary, systemImage: "exclamationmark.circle")
                    .font(.caption.weight(.medium))
                if let last = receipts.last { receipt(last) }
                HStack(spacing: 8) {
                    if let progress, progress.totalSteps > progress.results.count {
                        Text("\(progress.totalSteps - progress.results.count) remaining")
                            .foregroundStyle(.secondary)
                    }
                    Button("Type command", action: session.openTyping)
                    Button("Dismiss", systemImage: "xmark", action: session.dismissFeedback)
                        .labelStyle(.iconOnly)
                }
                .font(.caption2)
            } else if !receipts.isEmpty && session.phase != .listening && session.phase != .finalizing {
                ForEach(receipts, content: receipt)
            } else if let message = session.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            } else if let status = session.statusLabel {
                Text(engine.commandBusy ? progress?.activeStep ?? status : status)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(session.phase == .listening ? Color.accentColor : Color.secondary)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            } else if let idleSuggestion {
                Text(idleSuggestion).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: receipts.map(\.id))
        .task(id: receipts.last?.id) {
            guard let id = receipts.last?.id, !reduceMotion else { return }
            do { try await Task.sleep(for: .milliseconds(2_650)) } catch { return }
            emphasized = id
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("directive.progress")
    }

    private func receipt(_ result: DirectiveExecutionResult) -> some View {
        Label(result.spokenSummary, systemImage: "checkmark")
            .font(.caption.weight(.medium))
            .lineLimit(textSize.isAccessibilitySize ? nil : 1)
            .foregroundStyle(emphasized == result.id ? Color.accentColor : Color.primary)
            .accessibilityLabel(result.spokenSummary)
            .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 4)))
    }

    private func openPermissionSettings() {
        #if os(iOS)
        let destination = UIApplication.openSettingsURLString
        #else
        let destination = engine.voiceSession.opensDictationSettings ?
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension" :
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
        #endif
        guard let url = URL(string: destination) else { return }
        openURL(url) { opened in
            if !opened { DirectiveDiagnostics.record(.appSettingsOpenFailed) }
        }
    }
}

/// The opt-in belongs in the host's existing privacy or voice settings.
public struct DirectiveWakePhraseToggle: View {
    private let engine: DirectiveEngine

    public init(engine: DirectiveEngine) {
        self.engine = engine
    }

    public var body: some View {
        Toggle(isOn: Binding(get: { engine.voiceSession.wakeEnabled }, set: engine.voiceSession.setWakeEnabled)) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Wake phrase")
                Text("Say “Hey Directive” while this app is active.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("directive.wakePreference")
    }
}

public extension View {
    /// Mount once on a stable scene or window when controls move between routes.
    func directiveVoiceLifecycle(engine: DirectiveEngine, enabled: Bool = true) -> some View {
        modifier(DirectiveVoiceLifecycle(engine: engine, enabled: enabled))
    }
}

private struct DirectiveVoiceLifecycle: ViewModifier {
    let engine: DirectiveEngine
    let enabled: Bool
    @State private var sceneOwner = UUID()
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @Environment(\.appearsActive) private var appearsActive
    #endif

    func body(content: Content) -> some View {
        let session = engine.voiceSession
        let active = scenePhase == .active
        #if os(macOS)
        let permissionHandoff = session.ownsScene(sceneOwner) &&
            (session.showsPermissionGuide || session.phase == .requesting)
        let eligible = enabled && (appearsActive || permissionHandoff)
        #else
        let eligible = enabled
        #endif
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                session.updateScene(active: phase == .active, enabled: eligible, background: phase == .background,
                                    owner: sceneOwner)
            }
            .onChange(of: eligible) { _, current in
                session.updateScene(active: active, enabled: current, owner: sceneOwner)
            }
            .onDisappear { session.updateScene(active: false, enabled: false, owner: sceneOwner) }
            .sheet(isPresented: Binding(
                get: { eligible && session.showsPermissionGuide },
                set: { if !$0 { session.dismissPermissionGuide() } }
            )) {
                VStack(alignment: .leading, spacing: 14) {
                    Label("Voice commands", systemImage: "waveform")
                        .font(.headline)
                    Text("Say a command, then pause to run it. This needs microphone and speech access.")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Type instead", action: session.openTyping)
                        Spacer()
                        Button("Continue", action: session.continuePermissionGuide)
                            .buttonStyle(.borderedProminent)
                    }
                }
                .padding(24)
                #if os(iOS)
                .presentationDetents([.medium])
                #else
                .frame(width: 380)
                #endif
            }
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
                .receive(on: RunLoop.main)) { notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                session.setSystemInterrupted(type == .began)
            }
            .onChange(of: session.phase) { _, phase in
                if phase == .listening, UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(notification: .announcement, argument: "Listening")
                }
            }
            #endif
    }
}

#if os(macOS)
/// A toolbar accessory has its own AppKit focus chain. Select its field editor
/// when the field is attached, after SwiftUI inserts the typing state.
private struct DirectiveToolbarCommandField: NSViewRepresentable {
    @Binding var text: String
    let submit: @MainActor () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = CommandTextField()
        field.placeholderString = "Type a command"
        field.controlSize = .small
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.setAccessibilityIdentifier("directive.input")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: DirectiveToolbarCommandField

        init(_ parent: DirectiveToolbarCommandField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { parent.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.text = textView.string
            parent.submit()
            return true
        }
    }

    @MainActor private final class CommandTextField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
#endif
