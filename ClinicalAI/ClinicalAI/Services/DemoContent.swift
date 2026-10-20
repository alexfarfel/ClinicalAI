// DemoContent.swift
// ClinicalAI — Scripted Demo Mode Content
//
// All canned data for Demo Mode lives in this single file: the simulated transcript,
// the bundled exam photos, the SOAP note Claude would have produced, and the scripted
// Voice Consult turns. Keeping it in one place makes the whole demo scenario auditable
// at a glance and keeps MockGlassesService / MockLLMService focused on *behavior*
// rather than *content*.
//
// Scenario: Maria Chen, 34, fell on a staircase two days ago. Chief complaint is right
// knee pain; exam also turns up a shin abrasion from the same fall and an unrelated
// forearm rash. Three bundled placeholder photos (knee / shin / forearm) match the three
// exam findings referenced in the transcript and the final note.

import Foundation

enum DemoContent {

    // MARK: - Transcript script

    /// One line of the simulated encounter. `delay` is how long to wait (seconds)
    /// after the previous line before this one appears in the live transcript view.
    struct TranscriptLine {
        let speaker: String   // "Physician" or "Patient"
        let text: String
        let delay: Double
    }

    /// Roughly 35 seconds end-to-end when played back with these delays — matches the
    /// "streams in over 30-40 seconds" spec for Demo Mode.
    static let transcriptScript: [TranscriptLine] = [
        .init(speaker: "Physician", text: "Good morning, Maria. I heard you took a fall — tell me what happened.", delay: 0.5),
        .init(speaker: "Patient", text: "I slipped on the stairs two days ago and landed hard on my right knee.", delay: 3.0),
        .init(speaker: "Patient", text: "It's been swollen and painful to put weight on ever since.", delay: 3.0),
        .init(speaker: "Physician", text: "Any popping or a giving-way sensation when it happened?", delay: 2.5),
        .init(speaker: "Patient", text: "No popping, but it did feel unstable for a few seconds right after.", delay: 2.5),
        .init(speaker: "Physician", text: "Let's take a look. I'm also noticing a scrape on your shin — is that from the same fall?", delay: 2.5),
        .init(speaker: "Patient", text: "Yes, I scraped it on the edge of the step.", delay: 2.5),
        .init(speaker: "Physician", text: "I'll get a picture of that and the knee for the chart.", delay: 2.5),
        .init(speaker: "Physician", text: "While I'm looking — I notice a rash on your forearm. Has that been there long?", delay: 3.0),
        .init(speaker: "Patient", text: "About a week. It's itchy, especially at night.", delay: 2.5),
        .init(speaker: "Physician", text: "Any new soaps, detergents, or lotions recently?", delay: 2.5),
        .init(speaker: "Patient", text: "I did switch laundry detergent about ten days ago.", delay: 2.5),
        .init(speaker: "Physician", text: "That timing fits. I'll photograph the rash too.", delay: 2.5),
        .init(speaker: "Physician", text: "Okay Maria, let's go over what I'm seeing and what we'll do next.", delay: 3.0),
    ]

    /// The full transcript as one string, in "Speaker: text" form — this is what gets
    /// stored as the session's transcription once the scripted playback finishes (or the
    /// physician ends the encounter early), so `generateNote` has something to reference.
    static let fullTranscript: String =
        transcriptScript.map { "\($0.speaker): \($0.text)" }.joined(separator: " ")

    // MARK: - Bundled exam photos

    /// Asset catalog names for the three bundled placeholder exam illustrations.
    /// `MockGlassesService.capturePhoto()` cycles through these in order.
    static let examPhotoAssetNames = ["DemoPhotoKnee", "DemoPhotoWound", "DemoPhotoRash"]

    // MARK: - SOAP note

    /// A complete, hand-written SOAP note that explicitly references all three demo
    /// exam photos — stands in for what Claude would have returned from the real API.
    static func soapNote(sessionId: UUID) -> ClinicalNote {
        let rawJSON = """
        {
          "chiefComplaint": "Right knee pain and swelling after a fall two days ago",
          "historyOfPresentIllness": "Demo note.",
          "physicalExamFindings": "Demo note.",
          "assessment": "Demo note.",
          "plan": "Demo note."
        }
        """
        return ClinicalNote(
            id: UUID(),
            encounterSessionId: sessionId,
            generatedAt: Date(),
            chiefComplaint: "Right knee pain and swelling after a fall two days ago",
            historyOfPresentIllness: """
                Ms. Chen is a 34-year-old female who presents 2 days after slipping on a \
                staircase at home, landing on her right knee. She reports immediate swelling \
                and pain with weight-bearing. She denies a popping sensation but describes \
                brief subjective instability immediately after the fall; none since. She also \
                sustained a scrape to the right shin in the same fall. Separately, she reports \
                a 1-week history of an itchy forearm rash that began roughly three days after \
                switching laundry detergents — timing consistent with a contact irritant.
                """,
            physicalExamFindings: """
                Right knee: Visible swelling and ecchymosis over the anterior and medial knee \
                (exam photo — knee). No gross deformity. Full active range of motion with pain \
                at end-range flexion. Stable to varus/valgus stress; negative Lachman and anterior \
                drawer. Able to bear weight with a mild limp.
                Right shin: Superficial abrasion approximately 3 cm, dry with early scabbing, \
                mild surrounding erythema, no active bleeding or purulent discharge (exam photo — \
                shin abrasion).
                Right forearm: Well-demarcated erythematous, excoriated patches over the volar \
                forearm, no vesicles or bullae (exam photo — forearm rash). Findings consistent \
                with contact dermatitis.
                """,
            assessment: """
                1. Right knee contusion / soft tissue injury — low suspicion for ligamentous \
                instability given stable exam and absence of a popping sensation; Ottawa Knee \
                Rule not met (able to bear weight, no isolated patellar/fibular head tenderness), \
                imaging not indicated today.
                2. Superficial shin abrasion, healing appropriately, no signs of infection.
                3. Contact dermatitis, right forearm, likely related to new laundry detergent \
                (temporal association ~10 days).
                """,
            plan: """
                1. Knee: RICE (rest, ice, compression, elevation), OTC acetaminophen or ibuprofen \
                for pain. Return or obtain knee X-ray if pain worsens, instability develops, or no \
                improvement in 1 week.
                2. Shin abrasion: Keep clean and covered, plain petrolatum ointment daily; return \
                precautions for spreading redness, warmth, or drainage (signs of infection).
                3. Rash: Discontinue the new laundry detergent; switch to a fragrance-free \
                alternative. Low-potency topical corticosteroid (hydrocortisone 1%) BID to affected \
                area for up to 2 weeks. Oral antihistamine PRN itching.
                4. Follow-up in 1–2 weeks, sooner if any of the above worsens.
                """,
            rawJSON: rawJSON,
            isEdited: false
        )
    }

    // MARK: - Voice Consult script

    /// Scripted post-encounter Voice Consult turns. Driving `VoiceConsultationViewModel`
    /// with this script (instead of real microphone input + a live API call) is what lets
    /// Demo Mode make zero network calls while still exercising the whole interaction.
    static let voiceConsultScript: [(question: String, answer: String)] = [
        (
            question: "What's the chance this is an ACL tear?",
            answer: """
                Low, based on what's in the note. The absence of an audible or felt pop at the \
                time of injury is reassuring, and your exam already demonstrated a stable \
                Lachman and anterior drawer with full active range of motion. ACL injuries \
                typically present with a pop, rapid effusion, and a positive Lachman test — none \
                of which are present here. The brief subjective instability right after the fall \
                is common with a simple contusion and doesn't by itself suggest ligamentous \
                injury. I'd keep it on the differential only if she develops recurrent giving-way \
                or the swelling doesn't trend down over the next week.
                """
        ),
        (
            question: "Should I order an X-ray today?",
            answer: """
                Not based on the Ottawa Knee Rule. That rule says imaging is indicated if the \
                patient is 55 or older, has isolated tenderness of the patella, isolated \
                tenderness of the fibular head, can't flex the knee to 90 degrees, or is unable \
                to bear weight both immediately and in the exam room. Your note documents that \
                she's bearing weight with only a mild limp and doesn't describe isolated bony \
                point tenderness, so she doesn't meet criteria today. Worth re-checking at the \
                1-week follow-up if she isn't improving.
                """
        ),
        (
            question: "Anything on the rash I should watch for?",
            answer: """
                Mainly ruling out infection versus a simple irritant or allergic contact \
                dermatitis. Watch for spreading warmth, increasing pain out of proportion to \
                exam, fever, or purulent drainage — those would point toward cellulitis rather \
                than dermatitis and change the plan to antibiotics rather than topical steroid. \
                Given the clean timing with the detergent switch and the well-demarcated, \
                excoriated-but-not-weeping appearance in the photo, contact dermatitis is by far \
                the more likely explanation.
                """
        ),
    ]
}
