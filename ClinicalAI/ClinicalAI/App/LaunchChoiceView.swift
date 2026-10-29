// LaunchChoiceView.swift
// ClinicalAI — First-Launch Mode Picker
//
// Shown once, before any other gate (Meta registration, API key setup), whenever
// AppMode has never been chosen. "Try Demo" drops straight into a fully scripted
// encounter with no further setup. "Connect Glasses" enters Real mode, which then
// goes through the existing Meta registration + API key gates exactly as before.
//
// The choice is persisted via @AppStorage(AppMode.storageKey) so it survives relaunch;
// SettingsView lets the physician switch it later.

import SwiftUI

struct LaunchChoiceView: View {

    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .notSet

    var body: some View {
        VStack(spacing: 32) {
            Spacer()

            VStack(spacing: 10) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 60, weight: .thin))
                    .foregroundStyle(.blue)

                Text("ClinicalAI")
                    .font(.largeTitle.weight(.bold))

                Text("Ambient clinical documentation for Meta AI glasses")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            Spacer()

            VStack(spacing: 14) {
                Button {
                    choose(.demo)
                } label: {
                    Label("Try Demo", systemImage: "play.circle.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    choose(.real)
                } label: {
                    Label("Connect Glasses", systemImage: "eyeglasses")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Text("""
                    Demo mode simulates a full patient encounter with a scripted patient and \
                    sample exam photos — no glasses, API key, or network access required. \
                    You can switch modes anytime in Settings.
                    """)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 40)
        }
    }

    private func choose(_ mode: AppMode) {
        AppServices.shared.setMode(mode)
        // Read back: Real mode falls back to Demo if the SDK can't be configured.
        appMode = AppServices.shared.mode
    }
}

// MARK: - Preview

#Preview {
    LaunchChoiceView()
}
