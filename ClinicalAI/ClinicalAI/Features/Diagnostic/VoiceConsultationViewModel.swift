// VoiceConsultationViewModel.swift
// ClinicalAI — Voice Consultation Business Logic
//
// Drives VoiceConsultationView. Manages the full voice interaction loop:
//   idle → listening → thinking → speaking → idle (repeat)
//
// Responsibilities:
//   1. Live microphone capture via AVAudioEngine + SFSpeechRecognizer
//   2. Silence detection: after 1.5 s of no new words, auto-sends the question
//   3. Claude streaming response via LLMService.streamDiagnosticConsultation
//   4. Text-to-speech via AVSpeechSynthesizer, sentence-by-sentence as tokens arrive
//   5. Hands-free mode: automatically restarts listening after each spoken response
//
// Hardware push-to-talk (glasses side-tap):
//   EncounterViewModel receives GlassesHardwareEvent and posts Notification.Name.voiceConsultToggle
//   when the .voiceConsultToggle action fires. This ViewModel subscribes to that notification.
//   NotificationCenter is used (rather than AsyncStream sharing) because AsyncStream is
//   single-consumer and EncounterViewModel's stream is already consumed by its own loop.
//
// Concurrency rule (from CLAUDE.md): no @MainActor on class or init.
// Background tasks use [weak self] and guard nil self before mutating observable state.

import AVFoundation
import Foundation
import Speech

// MARK: - Notification name

extension Notification.Name {
    /// Posted by EncounterViewModel when the .voiceConsultToggle hardware action fires.
    /// Subscribe with NotificationCenter.default.notifications(named:) using async/await.
    static let voiceConsultToggle = Notification.Name("com.clinicalai.voiceConsultToggle")
}

// MARK: - VoiceConsultState

/// The four phases of the voice consultation interaction cycle.
enum VoiceConsultState: Equatable {
    /// Idle — waiting for mic tap or glasses side-tap.
    case idle
    /// Microphone active; SFSpeechRecognizer is producing live partial results.
    case listening
    /// Question sent to Claude; waiting for the first response token.
    case thinking
    /// Claude's response is streaming in and being read aloud sentence-by-sentence.
    case speaking
}

// MARK: - VoiceConsultMessage

/// A single exchange turn in the voice consultation (physician question or AI answer).
struct VoiceConsultMessage: Identifiable {
    let id: UUID
    /// "user" for physician turns, "assistant" for AI turns.
    let role: String
    let text: String
    let timestamp: Date

    init(role: String, text: String) {
        id        = UUID()
        self.role = role
        self.text = text
        timestamp = Date()
    }
}

// MARK: - SpeechSynthDelegate (private Obj-C bridge)

/// Converts AVSpeechSynthesizerDelegate callbacks to a Swift closure.
///
/// @unchecked Sendable is safe: AVSpeechSynthesizer fires its delegate on the same
/// thread the synthesizer was created on (typically main), and onUtteranceFinished
/// is set once at ViewModel init time before any delegate calls can fire.
private final class SpeechSynthDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onUtteranceFinished: (() -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        onUtteranceFinished?()
    }
}

// MARK: - VoiceConsultationViewModel

@Observable
final class VoiceConsultationViewModel {

    // MARK: - Dependencies

    private let session: EncounterSession
    /// The finalized SOAP note this consultation is grounded in. Voice Consult only ever
    /// launches post-encounter (from NoteView's "Discuss with AI" button), so a note is
    /// always available by construction — this is why it is non-optional.
    private let note: ClinicalNote
    private let llmService: any LLMServiceProtocol

    /// Demo Mode only: scripted (question, answer) turns. When non-nil, `toggleListening()`
    /// drives a fully scripted interaction instead of real microphone capture — no
    /// SFSpeechRecognizer, no network call, no API key. See `handleDemoToggle(_:)`.
    private let demoScript: [(question: String, answer: String)]?
    private var demoScriptIndex = 0

    // MARK: - Observable state (read by VoiceConsultationView)

    /// Current interaction phase — drives every UI transition in VoiceConsultationView.
    private(set) var consultState: VoiceConsultState = .idle

    /// Live partial transcription shown while the physician is speaking.
    private(set) var liveTranscript: String = ""

    /// Claude's response text, built token-by-token; shown and spoken simultaneously.
    private(set) var streamingResponseText: String = ""

    /// Full conversation history (chronological). First entry is always the auto-generated
    /// encounter context message — it is shown separately, not in the scrollable history.
    private(set) var messages: [VoiceConsultMessage] = []

    /// Non-nil when an error alert should be displayed.
    private(set) var errorMessage: String?

    /// When true, the app automatically restarts listening after Claude finishes speaking.
    /// This enables a true back-and-forth conversation without any tapping.
    var handsFreeModeEnabled: Bool = false

    // MARK: - Private: speech recognition

    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    // MARK: - Private: TTS

    private let synthesizer = AVSpeechSynthesizer()
    private let synthDelegate = SpeechSynthDelegate()
    /// Accumulates streaming tokens until a full sentence (ending ". " etc.) is ready to speak.
    private var pendingUtteranceBuffer: String = ""
    /// True once the Claude stream ends; gates finalizeResponse() in the delegate callback.
    private var streamingComplete: Bool = false

    // MARK: - Private: silence detection

    /// Polls every 200 ms; fires stopAndSend() after 1.5 s with no new transcript words.
    private var silenceTask: Task<Void, Never>?
    private var lastTranscriptText: String = ""
    private var lastTranscriptChangeTime: Date = .distantPast

    // MARK: - Private: streaming task

    private var streamingTask: Task<Void, Never>?

    // MARK: - Private: hardware notification task

    private var notificationTask: Task<Void, Never>?

    // MARK: - Init

    /// Creates the ViewModel.
    ///
    /// An opening context message is assembled from the session immediately (no API call).
    /// Subscribes to Notification.Name.voiceConsultToggle for glasses side-tap events.
    ///
    /// - Parameters:
    ///   - session:    The completed encounter. Passed to every Claude call as patient context.
    ///   - note:       The finalized (physician-reviewed) SOAP note. Drives the opening
    ///                 message so Claude discusses the actual assessment and plan rather
    ///                 than re-deriving them from the raw transcript.
    ///   - llmService: Defaults to MockLLMService for Previews; pass LLMService() from the View.
    init(
        session: EncounterSession,
        note: ClinicalNote,
        llmService: any LLMServiceProtocol = MockLLMService(),
        demoScript: [(question: String, answer: String)]? = nil
    ) {
        self.session    = session
        self.note       = note
        self.llmService = llmService
        self.demoScript = demoScript

        // Wire the AVSpeechSynthesizer delegate shim so we know when utterances finish.
        synthesizer.delegate = synthDelegate
        synthDelegate.onUtteranceFinished = { [weak self] in
            self?.handleUtteranceFinished()
        }

        // Seed history with a locally-assembled context message.
        messages = [VoiceConsultMessage(role: "assistant", text: buildOpeningMessage(for: session, note: note))]

        // Subscribe to glasses push-to-talk events forwarded via NotificationCenter.
        notificationTask = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .voiceConsultToggle) {
                guard let self else { break }
                await self.toggleListening()
            }
        }
    }

    deinit {
        notificationTask?.cancel()
        silenceTask?.cancel()
        streamingTask?.cancel()
        stopMicEngine()
        synthesizer.stopSpeaking(at: .immediate)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Public: interaction

    /// Starts microphone capture and live transcription.
    ///
    /// If currently speaking, interrupts the AI response first (physician takes the floor).
    func startListening() async {
        if consultState == .speaking {
            interrupt()
            // Brief pause so the audio session settles after synthesis stops.
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard consultState == .idle else { return }

        let authorized = await requestSpeechAuthorization()
        guard authorized else {
            errorMessage = "Speech recognition permission is required. Enable it in Settings → Privacy → Speech Recognition."
            return
        }

        liveTranscript           = ""
        lastTranscriptText       = ""
        lastTranscriptChangeTime = Date()
        consultState             = .listening

        do {
            try configureAudioSession()
            try startMicEngine()
        } catch {
            consultState = .idle
            errorMessage = "Microphone could not start: \(error.localizedDescription)"
            return
        }

        startSilenceDetection()
    }

    /// Stops microphone capture and sends the transcribed question to Claude.
    func stopAndSend() async {
        guard consultState == .listening else { return }
        silenceTask?.cancel()
        silenceTask = nil
        stopMicEngine()
        consultState = .idle

        let question = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        liveTranscript = ""
        guard !question.isEmpty else { return }

        await sendToClaud(question: question)
    }

    /// Toggles the mic: idle → start listening; listening → stop and send; speaking → interrupt.
    ///
    /// Called by both the on-screen mic button and the glasses side-tap notification.
    /// Demo Mode (`demoScript != nil`) routes through `handleDemoToggle(_:)` instead —
    /// no real microphone, no SFSpeechRecognizer, no network call.
    func toggleListening() async {
        if let demoScript, !demoScript.isEmpty {
            await handleDemoToggle(demoScript)
            return
        }
        switch consultState {
        case .idle:      await startListening()
        case .listening: await stopAndSend()
        case .speaking:  interrupt()
        case .thinking:  break  // can't interrupt before the first token arrives
        }
    }

    // MARK: - Private: Demo Mode scripted interaction

    /// Drives one scripted turn per tap, cycling through `demoScript`:
    ///   idle      → "speaks" the next scripted question into `liveTranscript`, then sends it
    ///   listening → cancel (physician tapped again before the simulated question finished)
    ///   speaking/thinking → interrupt, same as the real path
    private func handleDemoToggle(_ script: [(question: String, answer: String)]) async {
        switch consultState {
        case .idle:
            let turn = script[demoScriptIndex % script.count]
            demoScriptIndex += 1
            consultState = .listening
            liveTranscript = ""
            for word in turn.question.split(separator: " ") {
                guard consultState == .listening else { return }
                liveTranscript += liveTranscript.isEmpty ? String(word) : " " + word
                try? await Task.sleep(for: .milliseconds(90))
            }
            try? await Task.sleep(for: .milliseconds(400))
            guard consultState == .listening else { return }
            liveTranscript = ""
            consultState = .idle
            await sendDemoAnswer(question: turn.question, answer: turn.answer)
        case .listening:
            consultState = .idle
        case .speaking, .thinking:
            interrupt()
        }
    }

    /// Mirrors `sendToClaud(question:)` but streams a canned answer locally instead of
    /// calling `llmService` — guarantees zero network calls in Demo Mode regardless of
    /// which `LLMServiceProtocol` conformer happens to be injected.
    private func sendDemoAnswer(question: String, answer: String) async {
        messages.append(VoiceConsultMessage(role: "user", text: question))
        consultState           = .thinking
        streamingResponseText  = ""
        pendingUtteranceBuffer = ""
        streamingComplete      = false

        streamingTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, self.consultState == .thinking else { return }
            self.consultState = .speaking

            for token in answer.components(separatedBy: " ") {
                guard !Task.isCancelled else { break }
                try? await Task.sleep(for: .milliseconds(40))
                self.streamingResponseText  += token + " "
                self.pendingUtteranceBuffer += token + " "
                self.drainCompletedSentences()
            }
            guard !Task.isCancelled else { return }

            let tail = self.pendingUtteranceBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                self.speakImmediate(tail)
                self.pendingUtteranceBuffer = ""
            }
            self.streamingComplete = true
            if !self.synthesizer.isSpeaking {
                self.finalizeResponse()
            }
        }
    }

    /// Interrupts ongoing TTS and Claude streaming, returning to idle.
    ///
    /// The partial response (whatever was spoken so far) is preserved in history.
    func interrupt() {
        streamingTask?.cancel()
        streamingTask     = nil
        streamingComplete = false
        synthesizer.stopSpeaking(at: .immediate)
        pendingUtteranceBuffer = ""
        if !streamingResponseText.isEmpty {
            messages.append(VoiceConsultMessage(
                role: "assistant",
                text: streamingResponseText + " [interrupted]"
            ))
            streamingResponseText = ""
        }
        consultState = .idle
    }

    func clearError() { errorMessage = nil }

    // MARK: - Export

    /// Plain-text transcript of the full consultation, suitable for appending to a SOAP note.
    ///
    /// Skips the first entry (auto-generated context message) to avoid duplicating
    /// information already present in the note.
    var exportText: String {
        messages
            .dropFirst()
            .map { ($0.role == "user" ? "Physician" : "AI") + ": " + $0.text }
            .joined(separator: "\n\n")
    }

    // MARK: - Private: permissions

    private func requestSpeechAuthorization() async -> Bool {
        guard SFSpeechRecognizer.authorizationStatus() != .authorized else { return true }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    // MARK: - Private: audio session

    /// Configures AVAudioSession for simultaneous recording and playback.
    ///
    /// `.playAndRecord` lets AVSpeechSynthesizer play responses while the mic stays
    /// primed for the next question. `.allowBluetooth` routes through the glasses
    /// HFP mic when they are the active Bluetooth audio source.
    ///
    /// Sequencing note: AVAudioSession supports only one active category configuration
    /// at a time. Voice Consult now only launches post-encounter (from NoteView, after
    /// endEncounter() has already returned), and endEncounter() calls
    /// GlassesService.stopAudioCapture() — which calls setActive(false) — before
    /// transcription or note generation even begin. So by the time this method can run,
    /// the ambient encounter-recording session has been fully deactivated for at least
    /// several seconds. This eliminates the same-time "session already active for a
    /// different category" conflict that occurred when Voice Consult could be opened
    /// mid-encounter, while ambient capture was still holding the session.
    private func configureAudioSession() throws {
        let avSession = AVAudioSession.sharedInstance()
        try avSession.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.allowBluetooth, .defaultToSpeaker]
        )
        try avSession.setPreferredSampleRate(16_000)
        try avSession.setActive(true)
    }

    // MARK: - Private: microphone + recognizer

    private func startMicEngine() throws {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            throw NSError(
                domain: "VoiceConsult",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "SFSpeechRecognizer not available for en-US."]
            )
        }

        let engine = AVAudioEngine()
        audioEngine = engine

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults  = true
        // Allow server-side recognition for better medical vocabulary accuracy.
        request.requiresOnDeviceRecognition = false
        recognitionRequest = request

        // Feed mic audio buffers into the recognizer request.
        let inputNode = engine.inputNode
        let format    = inputNode.outputFormat(forBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if let result {
                let text = result.bestTranscription.formattedString
                self.liveTranscript = text
                if text != self.lastTranscriptText {
                    self.lastTranscriptText       = text
                    self.lastTranscriptChangeTime = Date()
                }
            }
            if let error {
                // Code 216 is the cancellation code thrown when we stop deliberately — not an error.
                let nsError = error as NSError
                guard !(nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 216) else {
                    return
                }
                self.errorMessage = "Speech recognition error: \(error.localizedDescription)"
            }
        }

        engine.prepare()
        try engine.start()
    }

    private func stopMicEngine() {
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
    }

    // MARK: - Private: silence detection

    /// Polls every 200 ms. If at least 2 words have been spoken and the transcript
    /// hasn't changed for 1.5 s, automatically calls stopAndSend().
    ///
    /// The 2-word minimum guards against accidental noise transcriptions (e.g. "uh", "um")
    /// triggering an API call.
    private func startSilenceDetection() {
        silenceTask?.cancel()
        silenceTask = Task { [weak self] in
            let silenceThreshold: TimeInterval = 1.5
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !Task.isCancelled else { break }
                // Require at least 2 words to filter out noise-triggered transcriptions.
                guard self.lastTranscriptText.split(separator: " ").count >= 2 else { continue }
                if Date().timeIntervalSince(self.lastTranscriptChangeTime) >= silenceThreshold {
                    await self.stopAndSend()
                    break
                }
            }
        }
    }

    // MARK: - Private: Claude streaming

    private func sendToClaud(question: String) async {
        messages.append(VoiceConsultMessage(role: "user", text: question))
        consultState           = .thinking
        streamingResponseText  = ""
        pendingUtteranceBuffer = ""
        streamingComplete      = false

        streamingTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Pass `note` on every turn (not just the opening message) so Claude
                // stays grounded in the actual chief complaint/assessment/plan for the
                // whole conversation, not just the first exchange.
                let stream = llmService.streamDiagnosticConsultation(
                    for: session,
                    note: note,
                    question: question
                )
                for try await token in stream {
                    guard !Task.isCancelled else { break }
                    // Transition from .thinking to .speaking on the very first token.
                    if consultState == .thinking { consultState = .speaking }
                    streamingResponseText  += token
                    pendingUtteranceBuffer += token
                    drainCompletedSentences()
                }
                guard !Task.isCancelled else { return }
                // Speak any remaining text that doesn't end with standard punctuation.
                let tail = pendingUtteranceBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty {
                    speakImmediate(tail)
                    pendingUtteranceBuffer = ""
                }
                streamingComplete = true
                // If the synthesizer queue is already empty (very short response), finalize now.
                if !synthesizer.isSpeaking {
                    finalizeResponse()
                }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage          = "Consultation failed: \(error.localizedDescription)"
                consultState          = .idle
                streamingResponseText = ""
            }
        }
    }

    // MARK: - Private: sentence extraction

    /// Extracts complete sentences from `pendingUtteranceBuffer` and queues each for TTS.
    ///
    /// Splits on ". " / "? " / "! " (and newline variants). Requires the extracted sentence
    /// to be at least 10 characters so abbreviations like "Dr." or "38.6°C" are not split.
    private func drainCompletedSentences() {
        let terminators = [". ", "? ", "! ", ".\n", "?\n", "!\n"]
        var progress = true
        while progress {
            progress = false
            for terminator in terminators {
                guard let range = pendingUtteranceBuffer.range(of: terminator) else { continue }
                // Sentence spans from start up to and including the punctuation mark.
                let sentence = String(pendingUtteranceBuffer[
                    pendingUtteranceBuffer.startIndex...range.lowerBound
                ])
                let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 10 else { continue }
                speakImmediate(trimmed)
                // Remove the spoken sentence (including the trailing space) from the buffer.
                pendingUtteranceBuffer = String(pendingUtteranceBuffer[range.upperBound...])
                progress = true
                break
            }
        }
    }

    private func speakImmediate(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let utterance             = AVSpeechUtterance(string: trimmed)
        // 0.52 is slightly faster than the default 0.5 — efficient for clinical use.
        utterance.rate            = 0.52
        utterance.pitchMultiplier = 1.0
        utterance.voice           = AVSpeechSynthesisVoice(language: "en-US")
        synthesizer.speak(utterance)
    }

    // MARK: - Private: TTS delegate

    /// Called by `SpeechSynthDelegate` whenever one utterance finishes.
    ///
    /// Finalizes the response only when BOTH conditions are true:
    ///   1. The Claude stream has fully completed (`streamingComplete == true`).
    ///   2. The synthesizer queue is empty (`!synthesizer.isSpeaking`).
    private func handleUtteranceFinished() {
        guard streamingComplete, !synthesizer.isSpeaking else { return }
        finalizeResponse()
    }

    /// Commits the completed response to history and resets to idle.
    ///
    /// In hands-free mode, schedules listening restart 600 ms later so there is
    /// a natural pause between the AI finishing and the mic opening again.
    private func finalizeResponse() {
        guard consultState == .speaking else { return }
        let completed         = streamingResponseText
        streamingResponseText = ""
        streamingComplete     = false
        if !completed.isEmpty {
            messages.append(VoiceConsultMessage(role: "assistant", text: completed))
        }
        consultState = .idle
        if handsFreeModeEnabled {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                // Demo Mode must never fall through to the real mic path here —
                // route back through toggleListening() so a demoScript (if any) keeps
                // driving the scripted turns instead of starting SFSpeechRecognizer.
                await self?.toggleListening()
            }
        }
    }

    // MARK: - Private: opening context message

    /// Builds the first "assistant" message from the finalized note and session. No API
    /// call is made — this is assembled locally so it renders instantly.
    ///
    /// Leads with the NOTE (chief complaint, assessment, plan) rather than the raw
    /// transcript: by the time Voice Consult is reachable, the physician has already
    /// reviewed the generated note, so that reviewed content — not a live half-blind
    /// transcript — is the right thing for Claude to discuss. The transcript is still
    /// included as a shorter excerpt for additional color.
    private func buildOpeningMessage(for session: EncounterSession, note: ClinicalNote) -> String {
        var parts: [String] = []

        parts.append("I have the completed clinical note. Chief complaint: \(note.chiefComplaint)")
        if !note.assessment.isEmpty {
            parts.append("Assessment: \(note.assessment)")
        }
        if !note.plan.isEmpty {
            parts.append("Plan: \(note.plan)")
        }

        if !session.fullTranscript.isEmpty {
            let preview = session.fullTranscript.count > 150
                ? String(session.fullTranscript.prefix(150)) + "…"
                : session.fullTranscript
            parts.append("Encounter transcript excerpt: \(preview)")
        }

        if !session.examFindings.isEmpty {
            let list = session.examFindings
                .map {
                    let ann = $0.annotation.isEmpty ? "finding captured" : $0.annotation
                    return "\($0.bodySystem.displayName): \(ann)"
                }
                .joined(separator: "; ")
            parts.append("Exam findings: \(list)")
        }

        parts.append("Tap the microphone or tap the side of your glasses to discuss the assessment and plan.")
        return parts.joined(separator: " ")
    }
}
