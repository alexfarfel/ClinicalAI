# ClinicalAI

## Demo vs. Real mode (TestFlight session)
- `AppMode` (notSet / demo / real) is persisted via `@AppStorage(AppMode.storageKey)`.
  First launch shows `LaunchChoiceView` ("Try Demo" / "Connect Glasses"); `SettingsView`
  lets the physician switch later.
- `AppServices.shared` (Services/AppServices.swift) is the ONLY place that resolves the
  glasses/LLM service pair or calls `Wearables.configure()`. Nothing else should ever
  construct `GlassesService()`/`LLMService()`/`MockGlassesService()`/`MockLLMService()`
  directly — every View reads `AppServices.shared.glassesService` /
  `AppServices.shared.llmService` so the app can never run real glasses against the mock
  LLM or vice versa.
- **`Wearables.configure()` is lazy, NOT called at app init.** It only runs the first
  time `AppServices.shared.mode` becomes `.real` (guarded by `didConfigureWearables`, so
  it only ever fires once per process even across repeated mode switches). Demo mode
  must launch cleanly with no Meta AI app installed and no glasses paired — do not
  reintroduce an eager `Wearables.configure()` call in `ClinicalAIApp.init()`. The
  Meta registration gate, the `onOpenURL`/Universal Link handlers, and the
  `registrationStateStream()` subscription in `ClinicalAIApp` are all guarded by
  `appMode == .real` for the same reason.
- Demo Mode content (scripted transcript, 3 bundled exam photos, canned SOAP note,
  scripted Voice Consult turns) lives in one file: `Services/DemoContent.swift`. Demo
  Mode makes zero network calls and needs no API key — `MockGlassesService` never
  touches MWDAT, and `VoiceConsultationViewModel`'s `demoScript` path bypasses both
  SFSpeechRecognizer and `llmService` entirely (scripted text streamed locally, read
  aloud with the on-device `AVSpeechSynthesizer`).
- `EncounterViewModel(isDemoMode:)` controls whether `startRecording()`/`endEncounter()`
  stream `DemoContent.transcriptScript` into `liveTranscript` or run the real
  audio-capture → `transcribeAudio()` pipeline.
- `.demoBanner()` (App/DemoBanner.swift) shows the "DEMO · simulated patient, no real
  data" strip. Apply it to any new top-level screen or sheet reachable while in Demo
  mode — sheets open a separate presentation context and don't inherit an ancestor's
  `safeAreaInset`, so it has to be applied again inside each one.

## Current Status (update this each session)
- Prompts 1-7 COMPLETE + audio/photo/note-gen + voice consult
- Pre-encounter consent sheet with timestamp added
- Audio capture fixed: .record + .measurement + allowBluetooth, Float32→Int16 tap
- SFSpeechRecognizer transcription in LLMService.transcribeAudio(), now CHUNKED
  (~30s segments — see MWDAT SDK Facts / device-testing fixes below)
- Photo capture now pre-fires before annotation sheet; image shown in sheet
- Note generation uses real transcript + real images via Claude multimodal API
- Console logs: 📝 audio capture started/stopped, transcription (per-chunk), photo,
  note generation, model string printed before every Claude API call
- Claude model bumped to "claude-sonnet-5" (was stale "claude-sonnet-4-20250514")
- Voice Consult moved to POST-encounter only — "Discuss with AI" button on NoteView,
  no longer available during active recording (see device-testing fixes below)
- Voice Consult now passes the finalized note on EVERY conversation turn (not just the
  opening message) — see device-testing fixes below
- Next: first real end-to-end encounter test with glasses, confirm chunked
  transcription covers a full 300–500s+ encounter and Voice Consult launches cleanly
  from NoteView, and confirm follow-up Voice Consult questions get note-grounded answers

## Device-testing fixes (later session — commit that followed bf2a072)
- Closed the scope gap flagged in commit bf2a072: the note's chief complaint/assessment/
  plan was only ever in the LOCALLY-DISPLAYED opening message, never in the actual
  Claude API prompt on follow-up turns. `LLMServiceProtocol.streamDiagnosticConsultation`
  now takes a `note: ClinicalNote?` parameter (alongside `session` and `question`);
  `buildDiagnosticUserMessage()` prepends the note's chief complaint/assessment/plan to
  the user message on EVERY call, not just the first. `VoiceConsultationViewModel` (live)
  and `DiagnosticViewModel` (unused sibling) both now pass their stored `note` through on
  every `sendMessage()`/`sendToClaud()` call. `diagnosticSystemPrompt` also updated to
  tell Claude how to treat a "Finalized clinical note" section when present. Both
  LLMService and MockLLMService print whether assessment/plan text is actually present
  in each turn's prompt — confirms it isn't just a turn-one artifact.

## Device-testing fixes (this session)
- Model string was stale ("claude-sonnet-4-20250514") in the single shared `model`
  constant in LLMService — both generateNote() and streamDiagnosticConsultation()
  read the same constant, so they were never out of sync with each other; the
  constant itself was just outdated. Now "claude-sonnet-5". Both call sites now
  print the model string immediately before the API call.
- SFSpeechRecognizer force-finalizes a single request after ~60s (true for BOTH
  on-device and server-side recognition, not just on-device) — a 300–500s+ encounter
  recording was only ever transcribing 0-1 words as a result. Fixed by splitting the
  PCM audio into ~30s chunks (LLMService.splitPCMIntoChunks), transcribing each with
  request.taskHint = .dictation, and concatenating. Logs "📝 chunk N transcribed: X words".
- Voice Consult could be opened mid-encounter while GlassesService's ambient
  AVAudioSession was still active — AVAudioSession only supports one active
  configuration at a time, so this could conflict with Voice Consult's own
  .playAndRecord activation. Fixed by moving Voice Consult to post-encounter only:
  removed from EncounterView (during recording), added as "Discuss with AI" on
  NoteView (after endEncounter() → note generated). VoiceConsultationView/ViewModel
  now require BOTH session and the finalized ClinicalNote; the opening message leads
  with the note's chief complaint/assessment/plan instead of raw transcript.
  GlassesService.stopAudioCapture() (which calls setActive(false)) already runs at
  the top of endEncounter(), well before Voice Consult can ever be reached, so the
  two AVAudioSession activations can no longer race.

## What this is
An iOS app that pairs with Meta AI smart glasses to function as an ambient clinical 
documentation assistant. The glasses capture audio and visual data during patient 
encounters. The app processes this through the Anthropic Claude API to generate 
structured SOAP-format physician notes incorporating physical exam findings. Phase 2 
adds a real-time AI diagnostic partner.

## Tech stack
- Swift 5.9 + SwiftUI (iOS 17 minimum)
- Meta AI glasses via Meta Wearables Swift SDK (verify current package URL at 
  https://developers.meta.com/)
- Anthropic Claude API (model: claude-sonnet-5)
- Swift Package Manager for dependencies

## Project structure
- ClinicalAI/App/ — app entry point and root navigation
- ClinicalAI/Features/Encounter/ — recording session management and active encounter UI
- ClinicalAI/Features/Notes/ — note generation, display, and editing (Phase 1)
- ClinicalAI/Features/Diagnostic/ — AI diagnostic partner chat interface (Phase 2)
- ClinicalAI/Services/GlassesService.swift — Meta SDK + Bluetooth connection
- ClinicalAI/Services/LLMService.swift — Claude API calls and prompt engineering
- ClinicalAI/Services/EncryptionService.swift — data encryption at rest
- ClinicalAI/Models/ — shared data structures

## Key rules — never break these
- API keys live in the iOS Keychain only. Never hardcode them in source files.
- Never persist raw audio or images after note generation is complete (patient privacy).
- All patient data must be encrypted at rest using CryptoKit.
- Always use async/await — no Combine, no callbacks.
- Every service must have a protocol and a Mock implementation for testing.
- Code must be extensively commented. The primary maintainer is a physician, not 
  a software engineer.

## Architecture pattern
MVVM: every Feature screen has a View (SwiftUI) and a ViewModel (@Observable).
Services are injected via protocol so they can be swapped for mocks during development.

## Physician workflow (what we're building toward)
1. Physician puts on glasses, opens the app, taps "Start Encounter"
2. App connects to glasses, audio recording begins
3. During exam, physician taps "Capture Finding" — glasses take a photo, physician 
   adds a brief annotation
4. Physician taps "End Encounter" — app sends transcript + images to Claude API
5. Claude returns a SOAP note incorporating visual exam findings
6. Physician reviews, edits, exports to EHR
7. (Phase 2) After the note is generated, "Discuss with AI" on NoteView opens a
   voice consultation grounded in the finalized note (chief complaint, assessment,
   plan) — not available during the active encounter (see device-testing fixes)

## Meta Wearables SDK
- Package: https://github.com/facebook/meta-wearables-dat-ios
- Imports: import MWDATCore, import MWDATCamera
- API reference: https://wearables.developer.meta.com/llms.txt?full=true
- The SDK works through the Meta AI app — glasses must be paired there first
- Key classes: Wearables (singleton), DeviceSession, Stream, AutoDeviceSelector
- Camera capture: stream.capturePhoto(format: .jpeg) triggers photoDataPublisher
- Audio: accessed via standard iOS Bluetooth audio profile (AVAudioSession)
- App Store submission not yet supported — distribute via release channels

## Known Mistakes — Never Do These
- WearableDevice does not exist in the MWDAT SDK. Never invent 
  type names — always verify against the API reference at 
  https://wearables.developer.meta.com/llms.txt?full=true
- Never wrap Text() views with Binding — pass String values 
  directly e.g. Text(device.name) not Text($device.name)
- Never use List(array) directly with custom types — always use 
  List { ForEach(array) { item in ... } }
- Do NOT put @MainActor on a SwiftUI View struct, a protocol, 
  or a Mock class/init — this causes cascading concurrency errors 
  with the project's Swift 6 upcoming-feature flags
- @Observable ViewModel: no @MainActor on class or init; use 
  default service values directly in init()
- View declares viewModel as: @State private var viewModel = EncounterViewModel()
  with NO custom init on the View
- ForEach over GlassesDevice arrays: use a @ViewBuilder helper 
  func that accepts [GlassesDevice] as an explicit parameter, 
  and write ForEach(devices, id: \GlassesDevice.id) { (d: GlassesDevice) in
  — the explicit key-path root avoids Binding<C> overload ambiguity
  from InferIsolatedConformances upcoming-feature flag
- Types passed across task/actor boundaries (e.g. GlassesDevice) 
  must conform to Sendable
- ShapeStyle.tertiaryLabel removed in iOS 26 SDK — use .tertiary
- URLSession instances must never be named `session` — use 
  `urlSession` to avoid conflicts with EncounterSession 
  parameters
- Info.plist must never be added to Copy Bundle Resources — 
  Xcode processes it automatically
- Multi-line Swift string literals: every line inside must be 
  indented at least as far as the closing triple-quote
  
  ## Git Structure
- Outer repo: ~/Desktop/ClinicalAI (git lives here)
- Swift files live in ClinicalAI/ClinicalAI/
- Previously had broken submodule — fixed in commit 54d80b1
- Always commit from ~/Desktop/ClinicalAI

## Current Status — COMPLETE
- ✅ Prompt 1: Project scaffold
- ✅ Prompt 2: Data models
- ✅ Prompt 3: GlassesService — real MWDAT SDK connected
- ✅ Prompt 4: LLMService — Claude API with Keychain
- ✅ Prompt 5: EncounterView — recording with glasses
- ✅ Prompt 6: NoteView — SOAP note review and export
- ✅ Prompt 7: DiagnosticView — AI diagnostic partner
- ✅ Meta glasses connected and authenticated
- ✅ All code on GitHub

## Next Steps
- Run first real encounter test with glasses
- IRB approval before any real patient data
- Share with e-HAIL and clinical informatics faculty
- Distribute via Meta release channel to pilot users

## MWDAT SDK Facts
- Correct imports: import
- CRITICAL: session.start() returning does NOT mean the 
  session is ready. Must wait for stateStream() to emit 
  .started before calling addStream(config:) — otherwise 
  addStream silently returns nil. Always: start() → 
  wait for .started via stateStream() → addStream()

