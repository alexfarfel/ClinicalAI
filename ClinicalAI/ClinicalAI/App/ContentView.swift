// ContentView.swift
// ClinicalAI — Root Navigation Shell
//
// The first view the user sees after the mode choice (and, in Real mode, the API key
// setup screen) completes. Routes to EncounterView, which owns its own NavigationStack
// and pushes NoteView / VoiceConsultationView internally — so applying `.demoBanner()`
// here (outside that stack) keeps the banner visible across all of those pushes too.
//
// TODO: Replace with a TabView once Notes history and Phase 2 Diagnostic tabs are built:
//   Tab 1 — EncounterView  (start / manage encounters)
//   Tab 2 — Notes list     (review previously generated notes)
//   Tab 3 — DiagnosticView (Phase 2 AI diagnostic partner)

import SwiftUI

struct ContentView: View {
    var body: some View {
        EncounterView()
            .demoBanner()
    }
}

#Preview {
    ContentView()
}
