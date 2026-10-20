// EncounterViewModel.swift
// ClinicalAI — Encounter Business Logic
//
// Manages the full lifecycle of one patient encounter:
//   idle → connecting → recording → processingNote → complete
//
// Hardware events from GlassesService and on-screen button taps both converge on
// the same captureExamFinding() method, so behavior is identical regardless of
// which input source the physician uses.
//
// Concurrency model:
// - @Observable handles property observation; no @MainActor on the class.
// - Background tasks (timer, polling, audio consumption) use [weak self] captures
//   and guard against nil self before mutating any state.

import Foundation

// MARK: - EncounterState

/// The UI lifecycle phase of the active encounter screen.
///
/// Distinct from `EncounterStatus` in the model layer (which tracks the persisted record).
/// This enum drives which UI elements are visible and which actions are available.
enum EncounterState: Equatable {
    /// No encounter in progress; waiting for the physician to start.
    case idle
    /// Bluetooth scan is running or SDK handshake is in progress.
    case connecting
    /// Encounter active — audio streaming, hardware events being processed.
    case recording
    /// Encounter ended — LLM is generating the SOAP note.
    case processingNote
    /// Note generated — trigger navigation to NoteView.
    case complete
}

// MARK: - EncounterViewModel

@Observable class EncounterViewModel {

    // MARK: - Injected services

    private let glassesService: any GlassesServiceProtocol
    private let llmService: any LLMServiceProtocol

    /// True when this encounter is running Demo Mode's scripted scenario instead of real
    /// audio capture + transcription. Drives `startRecording()`/`endEncounter()` to stream
    /// `DemoContent.transcriptScript` into `liveTranscript` rather than accumulating real
    /// PCM audio. Passed in by the View from `AppServices.shared.mode` — see AppServices.swift.
    private let isDemoMode: Bool

    // MARK: - Observable state (read by the View)

    /// Current lifecycle phase. Drives all conditional UI rendering.
    private(set) var state: EncounterState = .idle

    /// Mirrors `GlassesService.connectionStatus`. Synced by the connection-polling task.
    private(set) var connectionStatus: ConnectionStatus = .disconnected

    /// Mirrors `GlassesService.discoveredDevices`. Synced by the connection-polling task.
    private(set) var discoveredDevices: [GlassesDevice] = []

    /// The active encounter session. Non-nil from recording start through note generation.
    private(set) var currentSession: EncounterSession?

    /// Seconds elapsed since the encounter started. Drives the on-screen timer display.
    private(set) var elapsedTime: TimeInterval = 0

    /// Set when Claude returns a note. Setting this triggers navigation to NoteView.
    private(set) var generatedNote: ClinicalNote?

    /// The most recent hardware event received from the glasses.
    /// Automatically cleared ~600 ms after being set; the View uses this to trigger
    /// the flash animation that confirms a button press was registered.
    private(set) var lastHardwareTrigger: GlassesHardwareEvent?

    /// Non-nil when an error alert should be shown to the physician.
    private(set) var errorMessage: String?

    /// Demo Mode only: the scripted transcript, filled in line-by-line as
    /// `DemoContent.transcriptScript` plays out. Always empty in Real mode — real audio
    /// is only ever transcribed once, in a single batch, at `endEncounter()`.
    private(set) var liveTranscript: String = ""

    /// Convenience accessor — true while the LLM call is in flight.
    var isGeneratingNote: Bool { state == .processingNote }

    // MARK: - Audio accumulation

    /// Raw 16-bit PCM bytes accumulated from the glasses mic during the encounter.
    /// Cleared at the start of each recording; consumed once by transcribeAudio in endEncounter().
    private var accumulatedAudioData = Data()

    /// Wall-clock time when audio capture began — used to compute duration for logging.
    private var audioRecordingStart: Date?

    // MARK: - Voice consult toggle forwarding
    //
    // GlassesService delivers all hardware events to EncounterViewModel via a single
    // AsyncStream (single-consumer). To forward .voiceConsultToggle events to
    // VoiceConsultationViewModel without stream-sharing issues, we post a Notification
    // that any active VoiceConsultationViewModel can subscribe to.
    // No state is needed here — the post is fire-and-forget.

    // MARK: - Background tasks

    private var elapsedTimeTask: Task<Void, Never>?
    private var connectionPollingTask: Task<Void, Never>?
    private var audioConsumptionTask: Task<Void, Never>?
    private var hardwareTriggerClearTask: Task<Void, Never>?
    private var demoTranscriptTask: Task<Void, Never>?

    // MARK: - Init

    /// Creates the ViewModel with the services it depends on.
    ///
    /// The hardware event subscription starts immediately in a background Task and runs
    /// for the lifetime of the ViewModel. Events are silently ignored when
    /// `state != .recording`.
    ///
    /// Both parameters use opaque types (`some`) rather than existentials (`any`) so
    /// Swift can infer concrete types from the call site without boxing overhead.
    ///
    /// Pass the services to use. Production callers pass GlassesService(); Previews and
    /// tests pass MockGlassesService() to avoid touching real hardware.
    init(
        glassesService: any GlassesServiceProtocol = MockGlassesService(),
        llmService: any LLMServiceProtocol = MockLLMService(),
        isDemoMode: Bool = true
    ) {
        self.glassesService = glassesService
        self.llmService = llmService
        self.isDemoMode = isDemoMode

        // Capture the stream value before entering the Task so the closure
        // only needs a weak reference to self (not to glassesService).
        let hardwareStream = glassesService.hardwareEvents
        Task { [weak self] in
            for await event in hardwareStream {
                guard let self else { break }
                await self.receiveHardwareEvent(event)
            }
        }
    }

    // MARK: - Public: connection flow

    /// Begins a Bluetooth scan for nearby glasses and populates `discoveredDevices`.
    ///
    /// Sets `state` to `.connecting`. When devices appear, the View shows a picker.
    /// The physician then calls `connect(to:)` to select a device.
    func startDiscovery() async {
        state = .connecting
        errorMessage = nil
        startConnectionPolling()
        do {
            try await glassesService.startDiscovery()
            // Sync after the call returns (mock populates devices before returning;
            // live SDK populates them via the polling task while the call is awaited).
            discoveredDevices = glassesService.discoveredDevices
            connectionStatus = glassesService.connectionStatus
        } catch {
            state = .idle
            stopConnectionPolling()
            errorMessage = "Bluetooth scan failed: \(error.localizedDescription)"
        }
    }

    /// Connects to a specific discovered device, then immediately starts recording.
    ///
    /// - Parameter consentTimestamp: The moment the patient's consent was confirmed.
    ///   Stored in the resulting EncounterSession for audit purposes.
    func connect(to device: GlassesDevice, consentTimestamp: Date? = nil) async {
        errorMessage = nil
        do {
            try await glassesService.connect(to: device)
            connectionStatus = glassesService.connectionStatus
            stopConnectionPolling()
            await startRecording(consentTimestamp: consentTimestamp)
        } catch {
            state = .idle
            stopConnectionPolling()
            connectionStatus = glassesService.connectionStatus
            errorMessage = "Could not connect to \(device.name): \(error.localizedDescription)"
        }
    }

    // MARK: - Public: encounter actions

    /// Captures an exam finding and appends it to the session.
    ///
    /// **This is the single save entry-point regardless of input source.**
    ///
    /// - Parameters:
    ///   - annotation: Brief description typed by the physician. May be empty.
    ///   - preCapturedImage: Image data already obtained by calling `capturePhotoFromGlasses()`.
    ///     When nil (hardware-triggered path), the photo is captured here on the spot.
    func captureExamFinding(annotation: String, preCapturedImage: Data? = nil) async {
        print("ClinicalAI 📸 captureExamFinding called — glassesService.connectionStatus: \(glassesService.connectionStatus)")
        guard state == .recording, var session = currentSession else { return }

        let captureOffset = Date().timeIntervalSince(session.startTime)

        let imageData: Data?
        if let preCapturedImage {
            imageData = preCapturedImage
        } else {
            // Hardware-triggered path: capture the photo right now.
            do {
                imageData = try await glassesService.capturePhoto()
            } catch {
                print("ClinicalAI 📸 capturePhoto() failed in captureExamFinding: \(error.localizedDescription)")
                errorMessage = "Photo capture failed: \(error.localizedDescription)"
                imageData = nil
            }
        }

        let finding = ExamFinding(
            id: UUID(),
            timestamp: captureOffset,
            image: imageData,
            annotation: annotation,
            bodySystem: .general
        )
        session.examFindings.append(finding)
        currentSession = session
    }

    /// Triggers the glasses camera and returns the JPEG data.
    ///
    /// Call this from the View's "Capture Exam Finding" button BEFORE showing the
    /// annotation sheet so the physician sees the captured image while annotating.
    /// The returned Data is then passed to `captureExamFinding(annotation:preCapturedImage:)`.
    func capturePhotoFromGlasses() async -> Data? {
        print("ClinicalAI 📸 capturePhotoFromGlasses called — glassesService.connectionStatus: \(glassesService.connectionStatus)")
        guard state == .recording else { return nil }
        do {
            return try await glassesService.capturePhoto()
        } catch {
            print("ClinicalAI 📸 capturePhoto() failed in capturePhotoFromGlasses: \(error.localizedDescription)")
            errorMessage = "Photo capture failed: \(error.localizedDescription)"
            return nil
        }
    }

    /// Ends the active encounter, transcribes accumulated audio, calls Claude for a SOAP note,
    /// and clears raw patient data.
    ///
    /// On success: `generatedNote` is set and `state` becomes `.complete`.
    /// On LLM failure: `state` reverts to `.recording` so the physician can retry.
    func endEncounter() async {
        print("ClinicalAI 📝 endEncounter() called — llmService concrete type: \(type(of: llmService))")
        guard state == .recording, var session = currentSession else { return }

        state = .processingNote
        stopElapsedTimer()

        // Measure recording duration before stopping capture.
        // stopAudioCapture() deactivates the ambient AVAudioSession (setActive(false)) —
        // this must happen here, before transcription/note generation, so that by the time
        // the physician can reach Voice Consult (post-encounter, from NoteView), the
        // ambient session is guaranteed long since released and Voice Consult's own
        // .playAndRecord session activation can never race it.
        let recordingDuration = audioRecordingStart.map { Int(Date().timeIntervalSince($0)) } ?? 0
        glassesService.stopAudioCapture()
        audioConsumptionTask?.cancel()
        audioConsumptionTask = nil
        print("ClinicalAI 📝 audio capture stopped — \(recordingDuration) seconds recorded")

        if isDemoMode {
            // No real transcription step — the scripted transcript (whatever portion
            // played out, or the full script if the encounter ran long enough) IS the
            // transcript. Use the full script regardless of how much of it had streamed
            // into the UI, so a note generated from an early "End Encounter" tap is still
            // complete and consistent with the bundled demo photos.
            demoTranscriptTask?.cancel()
            demoTranscriptTask = nil
            session.audioSegments.append(TimestampedAudio(
                timestamp: 0,
                durationSeconds: Double(recordingDuration),
                transcription: DemoContent.fullTranscript
            ))
            currentSession = session
        } else {
            // Transcribe the accumulated PCM audio and store in the session so that
            // LLMService.generateNote() picks it up via session.fullTranscript.
            let capturedAudio = accumulatedAudioData
            accumulatedAudioData = Data()
            if !capturedAudio.isEmpty {
                do {
                    let transcript = try await llmService.transcribeAudio(capturedAudio)
                    let wordCount = transcript.split(separator: " ").count
                    print("ClinicalAI 📝 transcription complete — \(wordCount) words")
                    session.audioSegments.append(TimestampedAudio(
                        timestamp: 0,
                        durationSeconds: Double(recordingDuration),
                        transcription: transcript
                    ))
                    currentSession = session
                } catch {
                    print("ClinicalAI 📝 transcription failed: \(error.localizedDescription) — proceeding without transcript")
                }
            }
        }

        print("ClinicalAI 📝 transcript passed to generateNote(from:): \"\(session.fullTranscript)\"")
        do {
            let note = try await llmService.generateNote(from: session)

            // Privacy rule: raw image bytes must be cleared after note generation.
            currentSession?.clearRawImageData()
            currentSession?.status = .complete

            generatedNote = note
            state = .complete
        } catch {
            // Allow physician to retry without losing the session.
            state = .recording
            errorMessage = "Note generation failed: \(error.localizedDescription)"
        }
    }

    /// Disconnects the glasses and resets the entire encounter screen to idle.
    func disconnect() {
        glassesService.stopAudioCapture()
        glassesService.disconnect()
        stopElapsedTimer()
        stopConnectionPolling()
        audioConsumptionTask?.cancel()
        audioConsumptionTask = nil
        demoTranscriptTask?.cancel()
        demoTranscriptTask = nil
        accumulatedAudioData = Data()
        audioRecordingStart = nil
        liveTranscript = ""
        connectionStatus = .disconnected
        discoveredDevices = []
        currentSession = nil
        elapsedTime = 0
        generatedNote = nil
        state = .idle
    }

    /// Dismisses the current error alert.
    func clearError() {
        errorMessage = nil
    }

    // MARK: - Private: recording lifecycle

    private func startRecording(consentTimestamp: Date? = nil) async {
        // Reset audio accumulation buffer for this new recording.
        accumulatedAudioData = Data()
        audioRecordingStart = Date()
        liveTranscript = ""

        let session = EncounterSession(
            id: UUID(),
            startTime: Date(),
            endTime: nil,
            audioSegments: [],
            examFindings: [],
            status: .recording,
            consentTimestamp: consentTimestamp
        )
        currentSession = session
        elapsedTime = 0
        state = .recording
        startElapsedTimer()

        if isDemoMode {
            // No real audio pipeline in Demo Mode — stream the scripted transcript
            // straight into the UI instead. See startDemoTranscriptStreaming().
            startDemoTranscriptStreaming()
        } else {
            // Start audio capture and accumulate raw PCM chunks into accumulatedAudioData.
            // The buffer is consumed in endEncounter() for transcription.
            if let audioStream = try? await glassesService.startAudioCapture() {
                audioConsumptionTask = Task { [weak self] in
                    for await chunk in audioStream {
                        guard let self, self.state == .recording else { break }
                        self.accumulatedAudioData.append(chunk.data)
                    }
                }
            }
        }
    }

    /// Demo Mode only: plays `DemoContent.transcriptScript` into `liveTranscript` line by
    /// line, pacing each line by its scripted delay (~35 s total). Stops early if the
    /// encounter ends (or the task is cancelled) before the script finishes.
    private func startDemoTranscriptStreaming() {
        demoTranscriptTask?.cancel()
        demoTranscriptTask = Task { [weak self] in
            for line in DemoContent.transcriptScript {
                try? await Task.sleep(for: .seconds(line.delay))
                guard let self, self.state == .recording, !Task.isCancelled else { return }
                let entry = "\(line.speaker): \(line.text)"
                self.liveTranscript += self.liveTranscript.isEmpty ? entry : " " + entry
            }
        }
    }

    // MARK: - Private: hardware events

    private func receiveHardwareEvent(_ event: GlassesHardwareEvent) async {
        // Ignore hardware events outside of an active recording.
        guard state == .recording else { return }

        // Show flash animation in the View.
        setHardwareTrigger(event)

        // Reload the mapping on every event so Settings changes apply immediately.
        let mapping = HardwareActionMapping.load()
        let action = mapping.action(for: event)
        await executeAction(action)
    }

    /// Executes a GlassesAction — the common handler for both hardware and on-screen inputs.
    private func executeAction(_ action: GlassesAction) async {
        switch action {
        case .captureExamFinding:
            // Empty annotation when hardware-triggered; physician annotates afterwards.
            await captureExamFinding(annotation: "")
        case .startRecording:
            // Fires if the physician mapped single-tap to startRecording and presses
            // it while connected but before a recording has begun.
            if state == .connecting {
                await startRecording()
            }
        case .stopRecording:
            await endEncounter()
        case .voiceConsultToggle:
            // Forward to any active VoiceConsultationViewModel via NotificationCenter.
            // VoiceConsultationViewModel subscribes to .voiceConsultToggle using
            // NotificationCenter.default.notifications(named:) with async/await.
            NotificationCenter.default.post(name: .voiceConsultToggle, object: nil)
        case .dismiss:
            // Dismiss is purely UI-level; no ViewModel action needed here.
            // EncounterView observes lastHardwareTrigger and can respond to .dismiss
            // to close any open sheet.
            break
        }
    }

    // MARK: - Private: elapsed timer

    private func startElapsedTimer() {
        elapsedTimeTask?.cancel()
        elapsedTimeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let session = self.currentSession else { break }
                self.elapsedTime = Date().timeIntervalSince(session.startTime)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimeTask?.cancel()
        elapsedTimeTask = nil
    }

    // MARK: - Private: connection polling

    /// Polls the glasses service for connectionStatus and discoveredDevices at 250 ms intervals.
    ///
    /// Required because GlassesServiceProtocol is stored as an existential (`any`), which
    /// prevents SwiftUI's `@Observable` machinery from tracking the service's property
    /// changes directly. Polling bridges the gap until the Meta SDK integration provides
    /// a delegate-callback based update mechanism.
    private func startConnectionPolling() {
        connectionPollingTask?.cancel()
        connectionPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                self.connectionStatus = self.glassesService.connectionStatus
                self.discoveredDevices = self.glassesService.discoveredDevices
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func stopConnectionPolling() {
        connectionPollingTask?.cancel()
        connectionPollingTask = nil
    }

    // MARK: - Private: hardware trigger feedback

    /// Sets `lastHardwareTrigger` and schedules its automatic clearance after 600 ms.
    ///
    /// The 600 ms window matches the flash animation duration in EncounterView,
    /// ensuring the trigger is cleared once the animation completes.
    private func setHardwareTrigger(_ event: GlassesHardwareEvent) {
        lastHardwareTrigger = event
        hardwareTriggerClearTask?.cancel()
        hardwareTriggerClearTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            self?.lastHardwareTrigger = nil
        }
    }
}
