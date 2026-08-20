// LLMService.swift
// ClinicalAI — Claude API Integration and Prompt Engineering
//
// All communication with the Anthropic Claude API lives in this file.
// Responsibilities:
//   - Read the API key from the iOS Keychain (never from source code)
//   - Build multimodal prompts combining audio transcript text + Base64-encoded exam images
//   - Generate structured SOAP notes by calling the Claude Messages API
//   - Stream real-time diagnostic suggestions token-by-token (Phase 2)
//
// Security rules enforced here:
//   • The API key is read from Keychain at call time — it is never stored as a property.
//   • The key value is never interpolated into log messages.
//   • Image data is passed as Base64 directly to the API and not cached locally.
//
// Pattern: LLMServiceProtocol → LLMService (live) + MockLLMService (development/testing).

import Foundation
import Speech

// MARK: - LLMServiceError

/// Errors that the LLM service can throw or surface through the diagnostic stream.
enum LLMServiceError: LocalizedError {
    /// No API key has been saved to the Keychain yet. Show the setup screen.
    case apiKeyMissing
    /// The HTTP response was not an `HTTPURLResponse` (should never happen in practice).
    case invalidResponse
    /// The API returned a non-2xx status. Contains the status code and the API's error message.
    case httpError(statusCode: Int, message: String?)
    /// Claude returned a response but the text was not valid JSON or was missing required keys.
    case jsonParsingFailed(String)
    /// Claude returned a message with no content blocks (empty response).
    case noContentInResponse
    /// On-device speech recognition failed or is unavailable.
    case transcriptionFailed(String)

    var errorDescription: String? {
        switch self {
        case .apiKeyMissing:
            return "No API key is configured. Please enter your Anthropic API key in Settings."
        case .invalidResponse:
            return "The server returned an unexpected response format."
        case .httpError(let code, let message):
            let detail = message ?? "No detail provided."
            return "API request failed with status \(code): \(detail)"
        case .jsonParsingFailed(let detail):
            return "Could not parse the note returned by Claude: \(detail)"
        case .noContentInResponse:
            return "Claude returned an empty response. Please try again."
        case .transcriptionFailed(let reason):
            return "Audio transcription failed: \(reason)"
        }
    }
}

// MARK: - Private Codable types (Request)

/// A single block of content in an Anthropic Messages API request.
///
/// Content blocks can be either plain text or an image.
/// The image case encodes as a Base64 data URI per the Anthropic multimodal spec.
private enum ContentBlock: Encodable {
    case text(String)
    /// - Parameters:
    ///   - mediaType: MIME type such as `"image/jpeg"` or `"image/png"`.
    ///   - base64Data: Base64-encoded bytes of the image.
    case image(mediaType: String, base64Data: String)

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text):
            try container.encode("text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .image(let mediaType, let data):
            try container.encode("image", forKey: .type)
            let source = ImageSource(mediaType: mediaType, data: data)
            try container.encode(source, forKey: .source)
        }
    }

    private enum CodingKeys: String, CodingKey { case type, text, source }

    /// The `source` object required for image content blocks.
    private struct ImageSource: Encodable {
        let type = "base64"
        let mediaType: String
        let data: String

        enum CodingKeys: String, CodingKey {
            case type, data
            case mediaType = "media_type"
        }
    }
}

/// A single turn in the conversation history sent to the API.
private struct RequestMessage: Encodable {
    let role: String   // Always "user" for this app's single-turn requests.
    let content: [ContentBlock]
}

/// The full JSON body sent in every POST to /v1/messages.
///
/// `stream` uses `encodeIfPresent` so it is omitted (not null) when nil,
/// which is the correct way to request non-streaming mode from the Anthropic API.
private struct AnthropicRequest: Encodable {
    let model: String
    let maxTokens: Int
    let system: String
    let messages: [RequestMessage]
    let stream: Bool?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(model, forKey: .model)
        try c.encode(maxTokens, forKey: .maxTokens)
        try c.encode(system, forKey: .system)
        try c.encode(messages, forKey: .messages)
        try c.encodeIfPresent(stream, forKey: .stream)
    }

    enum CodingKeys: String, CodingKey {
        case model, system, messages, stream
        case maxTokens = "max_tokens"
    }
}

// MARK: - Private Codable types (Response)

/// Top-level response object returned by the non-streaming Messages API.
private struct AnthropicResponse: Decodable {
    let content: [ResponseContent]
}

/// One content block in an Anthropic API response.
private struct ResponseContent: Decodable {
    let type: String
    let text: String?
}

/// The five SOAP fields Claude is asked to return as JSON.
private struct SOAPNoteFields: Decodable {
    let chiefComplaint: String
    let historyOfPresentIllness: String
    let physicalExamFindings: String
    let assessment: String
    let plan: String
}

/// Error body returned by the Anthropic API on 4xx / 5xx responses.
private struct AnthropicErrorResponse: Decodable {
    let error: ErrorDetail
    struct ErrorDetail: Decodable {
        let message: String
    }
}

/// A single SSE event from the streaming endpoint.
///
/// Only `content_block_delta` events with `delta.type == "text_delta"` carry
/// text tokens; all other event types (ping, message_start, etc.) are ignored.
private struct StreamEvent: Decodable {
    let type: String
    let delta: Delta?

    struct Delta: Decodable {
        let type: String
        let text: String?
    }
}

// MARK: - LLMServiceProtocol

/// The interface through which the rest of the app requests AI-generated content.
///
/// Both methods read the API key from the Keychain at call time and throw (or surface
/// an error through the stream) if no key is available.
protocol LLMServiceProtocol {

    /// Generates a structured SOAP note from a completed encounter session.
    ///
    /// Combines the session's audio transcript with any captured exam-finding images
    /// into a single multimodal prompt. Claude returns a JSON object which is decoded
    /// into a `ClinicalNote` and linked back to the session via `encounterSessionId`.
    ///
    /// - Parameter session: The completed encounter. Must have a populated `fullTranscript`
    ///   and/or `examFindings` — calling with both empty is valid but will produce a sparse note.
    /// - Returns: A `ClinicalNote` with all five SOAP fields populated.
    /// - Throws: `LLMServiceError` variants for missing key, HTTP failures, or bad JSON.
    func generateNote(from session: EncounterSession) async throws -> ClinicalNote

    /// Streams a real-time AI diagnostic response, one text token at a time.
    ///
    /// The stream begins as soon as the function is called; no `await` is needed on
    /// the call site. Consume the stream with `for try await token in stream { ... }`.
    /// The stream ends when Claude finishes generating or an error occurs.
    ///
    /// Example use in a ViewModel:
    /// ```swift
    /// for try await token in llmService.streamDiagnosticConsultation(for: session, note: note, question: text) {
    ///     responseBuffer += token
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - session: The active/completed encounter, used to provide transcript and exam-
    ///     finding context to Claude.
    ///   - note: The finalized SOAP note, when consulting post-encounter. Included in the
    ///     prompt on EVERY call (not just an opening message) so Claude can discuss the
    ///     actual chief complaint, assessment, and plan throughout the WHOLE conversation —
    ///     not just answer the first question with that context and go blind afterward.
    ///     Pass `nil` for pre-encounter/mid-encounter consultations where no note exists yet.
    ///   - question: The physician's specific question or concern.
    /// - Returns: A throwing async stream of text tokens (individual words or sub-word pieces).
    func streamDiagnosticConsultation(
        for session: EncounterSession,
        note: ClinicalNote?,
        question: String
    ) -> AsyncThrowingStream<String, Error>

    /// Transcribes raw 16 kHz mono 16-bit PCM audio using SFSpeechRecognizer.
    ///
    /// Internally splits the audio into ~30 s chunks before transcribing — SFSpeechRecognizer
    /// force-finalizes any single request after roughly 60 seconds, so a full clinical
    /// encounter (300–500+ s) must be chunked or only the first portion is ever transcribed.
    /// Each chunk is written to its own temporary WAV file (WAV header prepended to the raw
    /// PCM), fed to SFSpeechRecognizer sequentially, and the temp file is deleted immediately
    /// after. The per-chunk transcripts are concatenated in order.
    ///
    /// - Parameter audioData: Raw 16-bit little-endian PCM bytes at 16 kHz, mono.
    ///   This is the format produced by the AVAudioEngine tap in GlassesService.
    /// - Returns: The physician's speech as a plain text string.
    /// - Throws: `LLMServiceError.transcriptionFailed` if speech recognition is unavailable
    ///   or authorization was denied.
    func transcribeAudio(_ audioData: Data) async throws -> String
}

// MARK: - LLMService (Live)

/// Production implementation. Makes real HTTPS calls to the Anthropic Claude API.
///
/// The API key is read from the iOS Keychain on every call — it is never stored
/// as a property of this class to reduce the risk of it appearing in memory dumps or logs.
final class LLMService: LLMServiceProtocol {

    // MARK: Constants

    /// The Claude model to use. Pin to a specific version so API changes don't break parsing.
    ///
    /// Single shared constant — read by BOTH generateNote() and streamDiagnosticConsultation(),
    /// so there is only ever one place to update when Anthropic ships a new model. (A prior
    /// "Sonnet 4" deprecation error traced back to this string; both call sites were already
    /// wired to this same constant, so there was never a risk of one being updated and not
    /// the other — the error was simply this constant being stale everywhere at once.)
    private let model = "claude-sonnet-5"

    /// Maximum tokens in Claude's response for note generation.
    /// SOAP notes are typically 300–600 words; 2048 tokens is generous headroom.
    private let noteMaxTokens = 2048

    /// Maximum tokens for a streaming diagnostic response.
    private let diagnosticMaxTokens = 1024

    /// System prompt for SOAP note generation. Instructs Claude to return strict JSON.
    private let noteSystemPrompt = """
        You are a clinical documentation assistant. Analyze the clinical encounter \
        transcript and physical examination images provided. Generate a structured \
        SOAP note. For physical exam findings, incorporate observations from both \
        verbal descriptions and the provided images. Be precise and use standard \
        medical terminology. Return a JSON object with keys: chiefComplaint, \
        historyOfPresentIllness, physicalExamFindings, assessment, plan.
        """

    /// System prompt for the real-time diagnostic consultation chat (Phase 2).
    ///
    /// The finalized note's chief complaint/assessment/plan (when consulting
    /// post-encounter) is per-encounter data, so it travels in the dynamic user message
    /// built by buildDiagnosticUserMessage() on every turn — not here. This static prompt
    /// just tells Claude, once, how to treat that note section when it's present.
    private let diagnosticSystemPrompt = """
        You are an AI diagnostic partner assisting a physician, either during a clinical \
        encounter or afterward while discussing a finalized SOAP note. When the user \
        message includes a "Finalized clinical note" section (chief complaint, \
        assessment, plan), treat it as the physician's own reviewed conclusions and \
        discuss it directly — don't re-derive a fresh differential from scratch. \
        Otherwise, provide differential diagnoses with likelihood assessments, suggest \
        targeted exam maneuvers, and recommend diagnostic tests with rationale. Be \
        concise and clinically focused.
        """

    // MARK: Shared infrastructure

    /// Dedicated URLSession. `ephemeral` disables disk caching so response bodies
    /// (which contain patient data) are never written to the filesystem.
    private let urlSession = URLSession(configuration: .ephemeral)

    private let decoder = JSONDecoder()
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = .withoutEscapingSlashes
        return e
    }()

    // MARK: LLMServiceProtocol

    func generateNote(from session: EncounterSession) async throws -> ClinicalNote {
        let apiKey = try loadAPIKey()

        let content = buildNoteContent(for: session)
        let requestBody = AnthropicRequest(
            model: model,
            maxTokens: noteMaxTokens,
            system: noteSystemPrompt,
            messages: [RequestMessage(role: "user", content: content)],
            stream: nil
        )
        let urlRequest = try buildURLRequest(path: "messages", apiKey: apiKey, body: requestBody)

        print("ClinicalAI 📝 generateNote() calling Claude API with model: \(model)")
        let (data, response) = try await urlSession.data(for: urlRequest)

        guard let http = response as? HTTPURLResponse else {
            throw LLMServiceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let message = (try? decoder.decode(AnthropicErrorResponse.self, from: data))?.error.message
            throw LLMServiceError.httpError(statusCode: http.statusCode, message: message)
        }

        let apiResponse = try decoder.decode(AnthropicResponse.self, from: data)
        guard let rawText = apiResponse.content.first(where: { $0.type == "text" })?.text else {
            throw LLMServiceError.noContentInResponse
        }

        let note = try parseNoteResponse(rawText: rawText, sessionId: session.id)
        print("ClinicalAI 📝 note generation complete")
        return note
    }

    /// Number of raw PCM bytes per second at 16 kHz / 16-bit / mono: 16,000 × 2 × 1.
    /// Used to convert chunk duration (seconds) into a byte offset for splitting.
    private let pcmBytesPerSecond = 32_000

    /// Target length of each transcription chunk, in seconds.
    ///
    /// SFSpeechRecognizer has a roughly 60-second practical limit per single request
    /// before Apple force-finalizes recognition (true for both on-device AND server-side
    /// recognition — it is not just an on-device restriction). A single clinical encounter
    /// can run 300–500+ seconds, so without chunking only the first ~60 s (often less) is
    /// ever transcribed and everything after is silently dropped. 30 s keeps every chunk
    /// safely under that ceiling.
    private let transcriptionChunkSeconds = 30

    func transcribeAudio(_ audioData: Data) async throws -> String {
        guard !audioData.isEmpty else {
            throw LLMServiceError.transcriptionFailed("No audio data to transcribe.")
        }

        // Request speech recognition authorization if needed.
        let authStatus = SFSpeechRecognizer.authorizationStatus()
        if authStatus != .authorized {
            let granted: SFSpeechRecognizerAuthorizationStatus = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard granted == .authorized else {
                throw LLMServiceError.transcriptionFailed(
                    "Speech recognition permission denied. Enable it in Settings → Privacy → Speech Recognition."
                )
            }
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            throw LLMServiceError.transcriptionFailed(
                "SFSpeechRecognizer is not available on this device or locale."
            )
        }

        // Split the full recording into ~30 s chunks and transcribe each sequentially,
        // then concatenate — see transcriptionChunkSeconds for why this is required.
        let chunks = splitPCMIntoChunks(audioData, chunkDurationSeconds: transcriptionChunkSeconds)
        let approxSeconds = audioData.count / pcmBytesPerSecond
        print("ClinicalAI 📝 transcribeAudio: \(audioData.count) bytes (~\(approxSeconds)s) split into \(chunks.count) chunk(s) of ~\(transcriptionChunkSeconds)s")

        var transcripts: [String] = []
        for (index, chunkPCM) in chunks.enumerated() {
            do {
                let chunkTranscript = try await transcribeChunk(chunkPCM, recognizer: recognizer)
                let wordCount = chunkTranscript.split(separator: " ").count
                print("ClinicalAI 📝 chunk \(index + 1) transcribed: \(wordCount) words")
                if !chunkTranscript.isEmpty {
                    transcripts.append(chunkTranscript)
                }
            } catch {
                // Don't let one bad chunk (e.g. a silent stretch the recognizer rejects)
                // discard the rest of a 5+ minute encounter — log and keep going.
                print("ClinicalAI 📝 chunk \(index + 1) transcription failed: \(error.localizedDescription) — skipping this chunk, continuing with the rest.")
            }
        }

        return transcripts.joined(separator: " ")
    }

    /// Transcribes a single PCM chunk (already sized to stay under SFSpeechRecognizer's
    /// practical per-request limit) via SFSpeechURLRecognitionRequest.
    private func transcribeChunk(_ pcmData: Data, recognizer: SFSpeechRecognizer) async throws -> String {
        // Write the PCM bytes to a temporary WAV file so SFSpeechURLRecognitionRequest can read it.
        let wavData = buildWAVData(from: pcmData)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".wav")
        try wavData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let request = SFSpeechURLRecognitionRequest(url: tempURL)
        request.shouldReportPartialResults = false
        // Allow server-side recognition for better medical vocabulary accuracy.
        request.requiresOnDeviceRecognition = false
        // .dictation (not .unspecified/.search/.confirmation) tells the recognizer this is
        // free-form extended speech rather than a short command — the correct hint for
        // 30-second clinical-encounter chunks, not a "Hey Siri"-style short utterance.
        request.taskHint = .dictation

        return try await withCheckedThrowingContinuation { continuation in
            var didResume = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !didResume else { return }
                if let error {
                    didResume = true
                    continuation.resume(throwing: LLMServiceError.transcriptionFailed(error.localizedDescription))
                } else if let result, result.isFinal {
                    didResume = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }
    }

    /// Splits raw 16-bit mono PCM data into sequential chunks of approximately
    /// `chunkDurationSeconds` each, aligned to 2-byte sample boundaries so no sample is split.
    private func splitPCMIntoChunks(_ pcmData: Data, chunkDurationSeconds: Int) -> [Data] {
        var chunkByteSize = pcmBytesPerSecond * chunkDurationSeconds
        chunkByteSize -= chunkByteSize % 2  // align to whole 16-bit samples

        guard chunkByteSize > 0, pcmData.count > chunkByteSize else {
            return [pcmData]
        }

        var chunks: [Data] = []
        var offset = pcmData.startIndex
        while offset < pcmData.endIndex {
            let end = min(offset + chunkByteSize, pcmData.endIndex)
            chunks.append(pcmData.subdata(in: offset..<end))
            offset = end
        }
        return chunks
    }

    /// Builds a 16-bit mono PCM WAV file by prepending the 44-byte RIFF header to raw PCM bytes.
    ///
    /// The input is assumed to be 16 kHz, 1 channel, 16-bit little-endian PCM — the exact format
    /// produced by the AVAudioEngine tap in GlassesService. SFSpeechURLRecognitionRequest accepts
    /// this WAV format directly.
    private func buildWAVData(from pcmData: Data) -> Data {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16  = 1
        let bitsPerSample: UInt16 = 16
        let byteRate   = sampleRate * UInt32(channels) * UInt32(bitsPerSample) / 8
        let blockAlign = channels * bitsPerSample / 8
        let dataSize   = UInt32(pcmData.count)

        var wav = Data()
        wav.reserveCapacity(44 + pcmData.count)

        // Helper to append any FixedWidthInteger as little-endian bytes.
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            wav.append(Data(bytes: &le, count: MemoryLayout<T>.size))
        }

        wav.append(contentsOf: "RIFF".utf8)     // chunk ID
        appendLE(36 + dataSize)                  // RIFF chunk size
        wav.append(contentsOf: "WAVE".utf8)      // format
        wav.append(contentsOf: "fmt ".utf8)      // sub-chunk 1 ID
        appendLE(UInt32(16))                     // sub-chunk 1 size (PCM)
        appendLE(UInt16(1))                      // audio format = PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        wav.append(contentsOf: "data".utf8)      // sub-chunk 2 ID
        appendLE(dataSize)                       // sub-chunk 2 size
        wav.append(pcmData)

        return wav
    }

    func streamDiagnosticConsultation(
        for encounterSession: EncounterSession,
        note: ClinicalNote?,
        question: String
    ) -> AsyncThrowingStream<String, Error> {
        // The closure captures the request-building work so it runs only when the stream
        // is first iterated, not at call time. This avoids blocking the caller.
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let apiKey = try self.loadAPIKey()
                    let userMessage = self.buildDiagnosticUserMessage(for: encounterSession, note: note, question: question)

                    // Confirm the note's assessment/plan text is actually present in THIS
                    // turn's prompt — runs on every call (turn 1, follow-ups, everything
                    // after), not just when the opening message is first displayed locally.
                    if let note, !note.assessment.isEmpty, !note.plan.isEmpty {
                        let assessmentIncluded = userMessage.contains(note.assessment)
                        let planIncluded = userMessage.contains(note.plan)
                        print("ClinicalAI 📝 streamDiagnosticConsultation() turn includes note context — assessment in prompt: \(assessmentIncluded), plan in prompt: \(planIncluded)")
                    } else {
                        print("ClinicalAI 📝 streamDiagnosticConsultation() turn has no note context (pre/mid-encounter call, or note has empty fields)")
                    }

                    let requestBody = AnthropicRequest(
                        model: self.model,
                        maxTokens: self.diagnosticMaxTokens,
                        system: self.diagnosticSystemPrompt,
                        messages: [RequestMessage(role: "user", content: [.text(userMessage)])],
                        stream: true
                    )
                    let urlRequest = try self.buildURLRequest(path: "messages", apiKey: apiKey, body: requestBody)

                    print("ClinicalAI 📝 streamDiagnosticConsultation() calling Claude API with model: \(self.model)")
                    let (bytes, response) = try await self.urlSession.bytes(for: urlRequest)
                    guard let http = response as? HTTPURLResponse else {
                        throw LLMServiceError.invalidResponse
                    }
                    guard (200...299).contains(http.statusCode) else {
                        throw LLMServiceError.httpError(statusCode: http.statusCode, message: nil)
                    }

                    // Parse Server-Sent Events (SSE). Each line is either:
                    //   "event: <type>"  — event type name (we ignore this line)
                    //   "data: <json>"   — JSON payload for the event
                    //   ""               — blank line separating events
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))
                        guard payload != "[DONE]" else { break }

                        if let eventData = payload.data(using: .utf8),
                           let event = try? self.decoder.decode(StreamEvent.self, from: eventData),
                           event.type == "content_block_delta",
                           let delta = event.delta,
                           delta.type == "text_delta",
                           let token = delta.text {
                            continuation.yield(token)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            // If the consumer cancels the for-await loop, also cancel the network task.
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Private helpers

    /// Reads the API key from the Keychain and converts KeychainError to LLMServiceError
    /// so callers only need to handle one error type.
    private func loadAPIKey() throws -> String {
        do {
            return try KeychainService.shared.loadAPIKey()
        } catch {
            throw LLMServiceError.apiKeyMissing
        }
    }

    /// Builds the ordered array of content blocks for the SOAP note request.
    ///
    /// Layout:
    ///   1. Text block with the full encounter transcript.
    ///   2. For each ExamFinding with image data: image block + annotation text block.
    ///   3. For annotation-only findings (image already cleared): plain text block.
    private func buildNoteContent(for session: EncounterSession) -> [ContentBlock] {
        var blocks: [ContentBlock] = []

        // Include the transcript even if it is empty — Claude handles sparse data gracefully.
        let transcript = session.fullTranscript.isEmpty
            ? "No audio transcript available — generate note from visual findings and any available context."
            : session.fullTranscript
        blocks.append(.text("Encounter transcript:\n\(transcript)"))

        let imageCount = session.examFindings.filter { $0.image != nil }.count
        print("ClinicalAI 📝 generating note with transcript (\(session.fullTranscript.split(separator: " ").count) words) + \(imageCount) images")

        // Append each exam finding. When an image is present, the adjacent annotation
        // text block tells Claude which body system the image belongs to.
        for finding in session.examFindings {
            if let imageData = finding.image {
                let mediaType = detectMediaType(imageData)
                let base64 = imageData.base64EncodedString()
                blocks.append(.image(mediaType: mediaType, base64Data: base64))
                blocks.append(.text(
                    "Physical exam finding (\(finding.bodySystem.displayName)): \(finding.annotation)"
                ))
            } else {
                // Image data was cleared post-note or was never captured; use annotation only.
                blocks.append(.text(
                    "Physical exam finding (\(finding.bodySystem.displayName)): \(finding.annotation)"
                ))
            }
        }

        return blocks
    }

    /// Builds the text-only user message for a diagnostic consultation.
    ///
    /// No images are sent here — this endpoint is optimised for real-time latency.
    ///
    /// When `note` is present (post-encounter consultations), its chief complaint,
    /// assessment, and plan are included FIRST, on every call — not only when building
    /// the locally-displayed opening message. Without this, Claude would answer the first
    /// question with the note in view (because the opening message shows it on-screen)
    /// but every actual API call would still only carry session.fullTranscript + exam
    /// findings, making follow-up answers blind to the assessment/plan the physician is
    /// actually trying to discuss.
    private func buildDiagnosticUserMessage(for session: EncounterSession, note: ClinicalNote?, question: String) -> String {
        var parts: [String] = []

        if let note {
            parts.append("Finalized clinical note — Chief complaint: \(note.chiefComplaint)")
            if !note.assessment.isEmpty {
                parts.append("Assessment:\n\(note.assessment)")
            }
            if !note.plan.isEmpty {
                parts.append("Plan:\n\(note.plan)")
            }
        }

        if !session.fullTranscript.isEmpty {
            parts.append("Current encounter transcript:\n\(session.fullTranscript)")
        }

        if !session.examFindings.isEmpty {
            let findingsSummary = session.examFindings
                .map { "\($0.bodySystem.displayName): \($0.annotation)" }
                .joined(separator: "\n")
            parts.append("Physical exam findings noted so far:\n\(findingsSummary)")
        }

        parts.append("Physician question: \(question)")
        return parts.joined(separator: "\n\n")
    }

    /// Constructs a URLRequest for the Anthropic Messages API.
    ///
    /// The API key is placed in the `x-api-key` header — never in the URL, query string,
    /// or request body, as those are more likely to appear in access logs.
    private func buildURLRequest(path: String, apiKey: String, body: AnthropicRequest) throws -> URLRequest {
        // Force-unwrapping a hand-written constant URL is safe; any typo would be caught
        // immediately in development.
        let url = URL(string: "https://api.anthropic.com/v1/\(path)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        // Pin the API version so breaking changes in future API versions don't affect us.
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try encoder.encode(body)
        return request
    }

    /// Extracts the JSON object from Claude's text response and decodes it into a `ClinicalNote`.
    ///
    /// Claude is instructed to return raw JSON, but it may occasionally wrap the object in
    /// a Markdown code block (` ```json ... ``` `). This method handles both cases.
    private func parseNoteResponse(rawText: String, sessionId: UUID) throws -> ClinicalNote {
        guard let jsonData = extractJSONData(from: rawText) else {
            throw LLMServiceError.jsonParsingFailed(
                "Could not locate a JSON object in Claude's response."
            )
        }
        do {
            let fields = try decoder.decode(SOAPNoteFields.self, from: jsonData)
            return ClinicalNote(
                id: UUID(),
                encounterSessionId: sessionId,
                generatedAt: Date(),
                chiefComplaint: fields.chiefComplaint,
                historyOfPresentIllness: fields.historyOfPresentIllness,
                physicalExamFindings: fields.physicalExamFindings,
                assessment: fields.assessment,
                plan: fields.plan,
                rawJSON: rawText,
                isEdited: false
            )
        } catch {
            throw LLMServiceError.jsonParsingFailed(error.localizedDescription)
        }
    }

    /// Robustly extracts a JSON object from a string that may contain Markdown code fences.
    ///
    /// Strategy:
    ///   1. Try parsing the raw text directly as JSON.
    ///   2. Strip ` ```json ` / ` ``` ` fences, then retry.
    ///   3. Find the outermost `{` and `}` and parse that substring.
    private func extractJSONData(from text: String) -> Data? {
        // 1 — Plain JSON (ideal case).
        if let data = text.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }

        // 2 — Strip common Markdown code fence patterns.
        var cleaned = text
        for prefix in ["```json\n", "```json\r\n", "```\n", "```\r\n"] {
            if cleaned.hasPrefix(prefix) { cleaned = String(cleaned.dropFirst(prefix.count)) }
        }
        if cleaned.hasSuffix("\n```") { cleaned = String(cleaned.dropLast(4)) }
        if cleaned.hasSuffix("```") { cleaned = String(cleaned.dropLast(3)) }
        let stripped = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = stripped.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }

        // 3 — Find the outermost { ... } as a last resort.
        if let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}") {
            let jsonSubstring = String(text[start...end])
            if let data = jsonSubstring.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                return data
            }
        }

        return nil
    }

    /// Detects whether image bytes are JPEG or PNG by inspecting the magic bytes header.
    ///
    /// The Anthropic API requires the correct `media_type` for each image block.
    /// JPEG: starts with `FF D8 FF`. PNG: starts with `89 50 4E 47`.
    private func detectMediaType(_ data: Data) -> String {
        if data.prefix(3) == Data([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        return "image/jpeg" // Default — the glasses are most likely to produce JPEG.
    }
}

// MARK: - MockLLMService

/// Development-only implementation that returns hardcoded data without hitting the API.
///
/// Use this in:
///   - Xcode Previews (no API key needed in the simulator).
///   - Unit tests (fast, deterministic, free).
///   - UI walkthroughs when demonstrating the app to non-medical stakeholders.
///
/// The note reflects a realistic community-acquired pneumonia case so reviewers can
/// evaluate the note format and layout with clinically meaningful content.
class MockLLMService: LLMServiceProtocol {

    func generateNote(from session: EncounterSession) async throws -> ClinicalNote {
        // Simulate the 3–8 s that a real API call takes so UI loading states can be tested.
        try await Task.sleep(for: .seconds(2))

        let rawJSON = """
        {
          "chiefComplaint": "Productive cough, fever, and right-sided chest pain for 3 days",
          "historyOfPresentIllness": "Mr. J.D. is a 52-year-old male with a history of type 2 \
        diabetes mellitus who presents with a 3-day history of productive cough with yellow-green \
        sputum, subjective fever measured at 38.9°C at home, and right-sided pleuritic chest pain \
        that worsens with deep inspiration. He reports associated fatigue and markedly decreased \
        appetite. He denies hemoptysis, orthopnea, or lower extremity edema. He completed a course \
        of antibiotics for an upper respiratory infection approximately 6 weeks ago. No sick contacts \
        identified. He is a former smoker with a 15 pack-year history, quit 8 years ago.",
          "physicalExamFindings": "Vital signs: Temperature 38.6°C, HR 98 bpm, BP 138/84 mmHg, \
        RR 20 breaths/min, O2 saturation 95% on room air. General: Alert and oriented ×3, in mild \
        respiratory distress. Pulmonary: Dullness to percussion over the right lower lobe posteriorly. \
        Tactile fremitus increased at the right lower lobe. Auscultation reveals crackles and bronchial \
        breath sounds in the right lower lobe; left lung fields clear. Visual exam image demonstrates \
        right-sided reduced excursion consistent with splinting. Cardiac: Regular rate and rhythm, no \
        murmurs or gallops. Skin: Mild diaphoresis noted.",
          "assessment": "1. Community-acquired pneumonia (CAP), right lower lobe — CURB-65 score \
        1 (age ≥65 not met; urea pending; RR 20; BP within normal limits; not confused); low severity, \
        outpatient management appropriate.\n2. Type 2 diabetes mellitus — unrelated to acute presentation; \
        monitor for hyperglycemia during illness.",
          "plan": "1. Amoxicillin-clavulanate 875/125 mg PO twice daily × 5 days.\n\
        2. Azithromycin 500 mg PO Day 1, then 250 mg PO Days 2–5 for atypical organism coverage.\n\
        3. Acetaminophen 1000 mg PO every 6 hours as needed for fever and pain.\n\
        4. Encourage oral hydration, target 2–3 L per day.\n\
        5. Follow-up in 48–72 hours or sooner if symptoms worsen or O2 saturation drops below 92%.\n\
        6. Return precautions: worsening dyspnea, hemoptysis, altered mental status → Emergency Department.\n\
        7. Chest X-ray follow-up in 6 weeks to confirm clearance and rule out underlying mass."
        }
        """

        return ClinicalNote(
            id: UUID(),
            encounterSessionId: session.id,
            generatedAt: Date(),
            chiefComplaint: "Productive cough, fever, and right-sided chest pain for 3 days",
            historyOfPresentIllness: """
                Mr. J.D. is a 52-year-old male with a history of type 2 diabetes mellitus \
                who presents with a 3-day history of productive cough with yellow-green sputum, \
                subjective fever measured at 38.9°C at home, and right-sided pleuritic chest pain \
                that worsens with deep inspiration. He reports associated fatigue and markedly \
                decreased appetite. He denies hemoptysis, orthopnea, or lower extremity edema. \
                He completed a course of antibiotics for an upper respiratory infection \
                approximately 6 weeks ago. No sick contacts identified. He is a former smoker \
                with a 15 pack-year history, quit 8 years ago.
                """,
            physicalExamFindings: """
                Vital signs: Temperature 38.6°C, HR 98 bpm, BP 138/84 mmHg, RR 20 breaths/min, \
                O2 saturation 95% on room air. General: Alert and oriented ×3, in mild respiratory \
                distress. Pulmonary: Dullness to percussion over the right lower lobe posteriorly. \
                Tactile fremitus increased at the right lower lobe. Auscultation reveals crackles \
                and bronchial breath sounds in the right lower lobe; left lung fields clear. \
                Visual exam image demonstrates right-sided reduced excursion consistent with splinting. \
                Cardiac: Regular rate and rhythm, no murmurs or gallops. Skin: Mild diaphoresis.
                """,
            assessment: """
                1. Community-acquired pneumonia (CAP), right lower lobe — CURB-65 score 1 \
                (age ≥65 not met; urea pending; RR 20; BP within normal limits; not confused); \
                low severity, outpatient management appropriate.
                2. Type 2 diabetes mellitus — unrelated to acute presentation; monitor for \
                hyperglycemia during illness.
                """,
            plan: """
                1. Amoxicillin-clavulanate 875/125 mg PO twice daily × 5 days.
                2. Azithromycin 500 mg PO Day 1, then 250 mg PO Days 2–5 (atypical coverage).
                3. Acetaminophen 1000 mg PO every 6 hours as needed for fever and pain.
                4. Encourage oral hydration, target 2–3 L per day.
                5. Follow-up in 48–72 hours or sooner if symptoms worsen or O2 saturation \
                drops below 92%.
                6. Return precautions: worsening dyspnea, hemoptysis, altered mental status \
                → Emergency Department.
                7. Chest X-ray follow-up in 6 weeks to confirm clearance and rule out \
                underlying mass.
                """,
            rawJSON: rawJSON,
            isEdited: false
        )
    }

    func transcribeAudio(_ audioData: Data) async throws -> String {
        // Return a plausible mock transcript so the note-generation prompt has something to work with.
        try await Task.sleep(for: .milliseconds(800))
        return "Patient presents with productive cough, fever of 38.9 degrees Celsius, and right-sided pleuritic chest pain for three days. He denies hemoptysis. He is a former smoker, quit eight years ago. On exam, decreased breath sounds at the right lower lobe with crackles."
    }

    func streamDiagnosticConsultation(
        for session: EncounterSession,
        note: ClinicalNote?,
        question: String
    ) -> AsyncThrowingStream<String, Error> {
        // Mirror the live implementation's confirmation log so console output looks the
        // same in Previews/tests as it does against the real API — every turn, not just
        // the first, should show whether note context (assessment/plan) is included.
        if let note, !note.assessment.isEmpty, !note.plan.isEmpty {
            print("ClinicalAI 📝 [Mock] streamDiagnosticConsultation() turn includes note context — assessment present: true, plan present: true")
        } else {
            print("ClinicalAI 📝 [Mock] streamDiagnosticConsultation() turn has no note context (pre/mid-encounter call, or note has empty fields)")
        }

        // Realistic diagnostic response streamed word-by-word to exercise the streaming UI.
        let fullResponse = """
            Based on the clinical presentation — productive cough, fever, pleuritic chest pain, \
            and right lower lobe findings — the differential includes:

            **High Likelihood**
            • Community-acquired pneumonia (CAP) — Streptococcus pneumoniae most likely given \
            acute lobar pattern, productive sputum, and fever.

            **Moderate Likelihood**
            • Atypical pneumonia (Mycoplasma pneumoniae, Legionella) — consider given patient age \
            and diabetes; Legionella more likely if recent hotel or spa exposure.
            • Pulmonary embolism — tachycardia (HR 98) with pleuritic pain warrants consideration; \
            low Wells score but elevated RR supports clinical evaluation.

            **Low Likelihood**
            • Lung abscess — would expect longer prodrome and more systemic toxicity.

            **Suggested Exam Maneuvers**
            • Whispered pectoriloquy at right lower lobe (consolidation vs. pleural effusion)
            • Assess for dullness vs. stony dullness to distinguish pneumonia from effusion

            **Recommended Tests**
            • CBC with differential, BMP, LFTs
            • Blood cultures ×2 before starting antibiotics
            • CXR PA and lateral (confirm lobar consolidation, assess for effusion)
            • Urine Legionella antigen
            • Procalcitonin and CRP (baseline for response monitoring)
            • Consider CT pulmonary angiography if PE cannot be excluded clinically
            """

        return AsyncThrowingStream { continuation in
            let task = Task {
                // Stream word-by-word at ~50 ms intervals to simulate realistic token delivery.
                let tokens = fullResponse.components(separatedBy: " ")
                for token in tokens {
                    guard !Task.isCancelled else { break }
                    try? await Task.sleep(for: .milliseconds(40))
                    continuation.yield(token + " ")
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
