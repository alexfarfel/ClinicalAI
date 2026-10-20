// VoiceConsultationView.swift
// ClinicalAI — Hands-Free Voice Consultation UI
//
// Replaces the text-chat DiagnosticView with a voice-first interface.
// The physician speaks questions; Claude's responses are read aloud.
// No typing is required — the glasses' side-tap works as push-to-talk.
//
// Layout (top → bottom):
//   ┌───────────────────────────────────────┐
//   │  Voice Consult          [Hands-Free ●] │  ← nav bar
//   ├───────────────────────────────────────┤
//   │                                       │
//   │      "Tap to speak" / "Listening…"    │  ← status label
//   │                                       │
//   │         ●  (100 pt mic button)        │  ← state-driven color/icon
//   │                                       │
//   │    ━━━━━━━━━━━━ waveform ━━━━━━━━━━━  │  ← visible while listening
//   │                                       │
//   │    Live transcript  / AI response     │  ← live text area
//   │                                       │
//   │  "or tap the side of your glasses"    │  ← hardware hint
//   │                                       │
//   │  Suggested phrases (before 1st turn)  │
//   │    ○ "What tests would you order?"    │
//   │    ○ "…"                              │
//   │                                       │
//   ├───────────────────────────────────────┤
//   │  Conversation                         │  ← history section
//   │  Physician: what tests?               │
//   │  AI: Based on the presentation…       │
//   └───────────────────────────────────────┘
//
// CLAUDE.md rules enforced here:
//   - No @MainActor on View struct
//   - viewModel declared with custom init (like DiagnosticView pattern)
//   - ForEach uses explicit type annotation to avoid Binding<C> ambiguity

import AVFoundation
import SwiftUI
import UIKit

// MARK: - VoiceConsultationView

struct VoiceConsultationView: View {

    @State private var viewModel: VoiceConsultationViewModel

    // MARK: - Init

    /// - Parameters:
    ///   - session: The completed encounter, for transcript/exam-finding context.
    ///   - note:    The finalized SOAP note. Voice Consult only launches post-encounter
    ///              (from NoteView's "Discuss with AI" button), so this is always
    ///              available — Claude opens the conversation grounded in the actual
    ///              reviewed assessment and plan, not a live half-blind transcript.
    ///
    /// The LLM service and (in Demo Mode) the scripted turns both come from
    /// `AppServices.shared` — never constructed directly here. See AppServices.swift.
    init(session: EncounterSession, note: ClinicalNote) {
        let services = AppServices.shared
        _viewModel = State(wrappedValue: VoiceConsultationViewModel(
            session: session,
            note: note,
            llmService: services.llmService,
            demoScript: services.mode == .demo ? DemoContent.voiceConsultScript : nil
        ))
    }

    // MARK: - Suggested phrases

    private let suggestedPhrases = [
        "What tests would you order?",
        "What's the most dangerous diagnosis to miss?",
        "Summarize this case for my attending",
        "What exam finding would change your thinking?",
    ]

    // MARK: - Body

    var body: some View {
        VStack(spacing: 0) {
            // ── Main interaction area ─────────────────────────────────────────────
            interactionPanel
                .frame(maxWidth: .infinity)

            Divider()

            // ── Scrollable conversation history ───────────────────────────────────
            historyPanel
        }
        .navigationTitle("Voice Consult")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarItems }
        .alert(
            "Voice Consult Error",
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.clearError() } }
            )
        ) {
            Button("OK", role: .cancel) { viewModel.clearError() }
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: - Interaction panel

    private var interactionPanel: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)

            // Status label — tells the physician what the app is doing right now.
            Text(statusLabelText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .animation(.easeInOut(duration: 0.2), value: viewModel.consultState)

            Spacer(minLength: 20)

            // ── Big mic button ────────────────────────────────────────────────────
            micButton

            Spacer(minLength: 16)

            // ── Animated waveform (visible while listening) ───────────────────────
            if viewModel.consultState == .listening {
                VoiceWaveformView()
                    .frame(height: 36)
                    .padding(.horizontal, 40)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }

            // ── Live text area (transcript while listening; response while speaking) ──
            centerTextArea
                .padding(.horizontal, 24)

            Spacer(minLength: 8)

            // ── Hardware hint ─────────────────────────────────────────────────────
            if let hint = glassesHint {
                Label(hint, systemImage: "eyeglasses")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 12)

            // ── Stop button (only while thinking or speaking) ─────────────────────
            if viewModel.consultState == .thinking || viewModel.consultState == .speaking {
                Button {
                    viewModel.interrupt()
                } label: {
                    Label("Stop", systemImage: "stop.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 4)
            }

            // ── Suggested phrases (only before the first real exchange) ───────────
            if viewModel.messages.count == 1 {
                suggestedPhrasesView
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }

            Spacer(minLength: 8)
        }
        .animation(.spring(duration: 0.3), value: viewModel.consultState)
    }

    // MARK: - Mic button

    private var micButton: some View {
        Button {
            Task { await viewModel.toggleListening() }
        } label: {
            ZStack {
                // Outer pulse ring — visible while listening.
                if viewModel.consultState == .listening {
                    Circle()
                        .fill(Color.red.opacity(0.18))
                        .frame(width: 132, height: 132)
                        .modifier(PulseModifier())
                }

                // Main button circle.
                Circle()
                    .fill(micButtonColor)
                    .frame(width: 100, height: 100)
                    .shadow(color: micButtonColor.opacity(0.35), radius: 12, y: 4)

                Image(systemName: micButtonIcon)
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(.white)
            }
        }
        .buttonStyle(.plain)
        // Thinking state: button still tappable but dimmed (no action — shown grayed out).
        .opacity(viewModel.consultState == .thinking ? 0.45 : 1.0)
        .disabled(viewModel.consultState == .thinking)
        .accessibilityLabel(micButtonAccessibilityLabel)
    }

    private var micButtonColor: Color {
        switch viewModel.consultState {
        case .idle:      return .blue
        case .listening: return .red
        case .thinking:  return Color(.systemGray)
        case .speaking:  return .teal
        }
    }

    private var micButtonIcon: String {
        switch viewModel.consultState {
        case .idle, .listening: return "mic.fill"
        case .thinking:         return "ellipsis"
        case .speaking:         return "speaker.wave.2.fill"
        }
    }

    private var micButtonAccessibilityLabel: String {
        switch viewModel.consultState {
        case .idle:      return "Start listening"
        case .listening: return "Stop and send question"
        case .thinking:  return "AI is thinking"
        case .speaking:  return "Interrupt AI response"
        }
    }

    // MARK: - Center text area

    @ViewBuilder
    private var centerTextArea: some View {
        let text = centerDisplayText
        if !text.isEmpty {
            Text(text)
                .font(.callout)
                .foregroundStyle(viewModel.consultState == .listening ? .primary : .secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .frame(minHeight: 60)
                .animation(.easeInOut(duration: 0.15), value: text)
        } else {
            // Reserve space so the layout doesn't jump when text appears.
            Color.clear
                .frame(minHeight: 60)
        }
    }

    private var centerDisplayText: String {
        switch viewModel.consultState {
        case .idle:
            return ""
        case .listening:
            return viewModel.liveTranscript.isEmpty
                ? "Listening…"
                : viewModel.liveTranscript
        case .thinking:
            return "AI is thinking…"
        case .speaking:
            // Show the streaming response as it builds — the last 200 chars so long
            // responses don't overflow the center area.
            let text = viewModel.streamingResponseText
            return text.count > 200 ? "…" + String(text.suffix(200)) : text
        }
    }

    // MARK: - Status label

    private var statusLabelText: String {
        switch viewModel.consultState {
        case .idle:      return "Tap the mic to speak, or tap your glasses"
        case .listening: return "Listening — will send after 1.5 s of silence"
        case .thinking:  return "AI is thinking…"
        case .speaking:  return "AI is speaking"
        }
    }

    // MARK: - Hardware hint

    /// Returns a phrase like "or tap the side of your glasses" based on the live mapping.
    private var glassesHint: String? {
        let m = HardwareActionMapping.load()
        if m.sideSingleTap       == .voiceConsultToggle { return "or tap the side of your glasses" }
        if m.sideDoubleTap       == .voiceConsultToggle { return "or double-tap the side arm" }
        if m.longPressSide       == .voiceConsultToggle { return "or long-press the side arm" }
        if m.cameraButtonPressed == .voiceConsultToggle { return "or press the camera button" }
        return nil
    }

    // MARK: - Suggested phrases

    private var suggestedPhrasesView: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Try saying:")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(suggestedPhrases, id: \.self) { phrase in
                HStack(spacing: 8) {
                    Image(systemName: "mic.circle")
                        .font(.caption)
                        .foregroundStyle(.blue.opacity(0.7))
                    Text(phrase)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Conversation history panel

    private var historyPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            if viewModel.messages.count > 1 {
                // Header row with export button.
                HStack {
                    Text("Conversation")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !viewModel.exportText.isEmpty {
                        ShareLink(
                            item: viewModel.exportText,
                            subject: Text("Voice Consultation"),
                            message: Text("AI consultation transcript from this encounter")
                        ) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            // Drop the first entry (auto-generated context message).
                            historyRows(Array(viewModel.messages.dropFirst()))

                            Color.clear
                                .frame(height: 1)
                                .id("history-bottom")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                    .frame(maxHeight: 260)
                    .onChange(of: viewModel.messages.count) { _, _ in
                        withAnimation(.spring(duration: 0.25)) {
                            proxy.scrollTo("history-bottom", anchor: .bottom)
                        }
                    }
                }
            } else {
                // No conversation yet — show the opening context message.
                Text(viewModel.messages.first?.text ?? "")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Renders one history entry per conversation turn.
    ///
    /// Accepts the array as an explicit parameter to give the compiler a concrete element
    /// type and avoid Binding<C> overload ambiguity from InferIsolatedConformances.
    @ViewBuilder
    private func historyRows(_ items: [VoiceConsultMessage]) -> some View {
        ForEach(items) { (msg: VoiceConsultMessage) in
            VStack(alignment: .leading, spacing: 2) {
                Text(msg.role == "user" ? "Physician" : "AI")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(msg.role == "user" ? Color.primary : Color.blue)
                Text(msg.text)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Toggle(isOn: $viewModel.handsFreeModeEnabled) {
                Label(
                    viewModel.handsFreeModeEnabled ? "Hands-Free On" : "Hands-Free",
                    systemImage: viewModel.handsFreeModeEnabled
                        ? "hands.sparkles.fill"
                        : "hands.sparkles"
                )
            }
            .toggleStyle(.button)
            .tint(viewModel.handsFreeModeEnabled ? .green : .secondary)
            .font(.caption.weight(.medium))
            .accessibilityLabel(
                viewModel.handsFreeModeEnabled
                    ? "Hands-free mode on — tap to turn off"
                    : "Hands-free mode off — tap to enable auto-listen after responses"
            )
        }
    }
}

// MARK: - VoiceWaveformView

/// Animated equalizer bars that bounce while the microphone is active.
///
/// Distinct from EncounterView's AnimatedWaveformView: red bars there indicate
/// encounter recording; blue bars here indicate voice consultation listening.
private struct VoiceWaveformView: View {
    @State private var heights: [CGFloat] = Array(repeating: 4, count: 20)

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, h in
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.blue, .blue.opacity(0.4)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 3, height: h)
                    .animation(.easeInOut(duration: 0.12), value: h)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(110))
                guard !Task.isCancelled else { break }
                heights = (0..<20).map { _ in CGFloat.random(in: 4...32) }
            }
        }
    }
}

// MARK: - PulseModifier

/// Continuously scales a view out and fades it — used for the listening pulse ring.
private struct PulseModifier: ViewModifier {
    @State private var scale: CGFloat = 1.0
    @State private var opacity: Double = 0.6

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .opacity(opacity)
            .onAppear {
                withAnimation(
                    .easeOut(duration: 1.1)
                        .repeatForever(autoreverses: false)
                ) {
                    scale   = 1.35
                    opacity = 0
                }
            }
    }
}

// MARK: - Preview

#Preview {
    let sampleSession = EncounterSession(
        id: UUID(),
        startTime: Date().addingTimeInterval(-600),
        endTime: Date(),
        audioSegments: [
            TimestampedAudio(
                timestamp: 0,
                durationSeconds: 45,
                transcription: "Patient reports 3-day history of productive cough and fever of 38.9 degrees. Denies hemoptysis."
            ),
        ],
        examFindings: [
            ExamFinding(
                id: UUID(),
                timestamp: 120,
                image: nil,
                annotation: "Right lower lobe crackles on auscultation",
                bodySystem: .pulmonary
            ),
        ],
        // Post-encounter now — Voice Consult only launches after the note is generated.
        status: .complete
    )
    let sampleNote = ClinicalNote(
        id: UUID(),
        encounterSessionId: sampleSession.id,
        generatedAt: Date(),
        chiefComplaint: "Productive cough and fever for 3 days",
        historyOfPresentIllness: "3-day history of productive cough with fever, denies hemoptysis.",
        physicalExamFindings: "Crackles right lower lobe on auscultation.",
        assessment: "1. Community-acquired pneumonia, right lower lobe.",
        plan: "1. Amoxicillin-clavulanate 875/125 mg PO BID × 5 days.\n2. Follow-up 48–72 hours.",
        rawJSON: "{}",
        isEdited: false
    )

    NavigationStack {
        VoiceConsultationView(session: sampleSession, note: sampleNote)
    }
}
