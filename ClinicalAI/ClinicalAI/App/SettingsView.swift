// SettingsView.swift
// ClinicalAI — Mode Switch, API Key Management, and App Info
//
// Reachable from EncounterView's toolbar. Lets the physician:
//   1. Switch between Demo and Real mode at any time (not just at first launch).
//   2. View, replace, or clear the Anthropic API key stored in the Keychain —
//      the only way to change the key after first-run setup.
//   3. See the installed app version/build.

import SwiftUI

struct SettingsView: View {

    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .notSet

    @State private var apiKeyInput: String = ""
    @State private var hasStoredKey: Bool = KeychainService.shared.hasAPIKey()
    @State private var showClearConfirmation = false
    @State private var showSaveConfirmation = false
    @State private var saveErrorMessage: String?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                modeSection

                if appMode == .real {
                    apiKeySection
                }

                aboutSection
            }
            .demoBanner()
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Clear API Key?", isPresented: $showClearConfirmation) {
                Button("Clear", role: .destructive) { clearKey() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You will need to re-enter your Anthropic API key to use Real mode again.")
            }
            .alert("Key Saved", isPresented: $showSaveConfirmation) {
                Button("OK", role: .cancel) {}
            }
            .alert(
                "Could Not Save Key",
                isPresented: Binding(
                    get: { saveErrorMessage != nil },
                    set: { if !$0 { saveErrorMessage = nil } }
                )
            ) {
                Button("OK", role: .cancel) { saveErrorMessage = nil }
            } message: {
                Text(saveErrorMessage ?? "")
            }
        }
    }

    // MARK: - Mode section

    private var modeSection: some View {
        Section {
            Picker("Mode", selection: $appMode) {
                Text("Demo").tag(AppMode.demo)
                Text("Real").tag(AppMode.real)
            }
            .pickerStyle(.segmented)
            .onChange(of: appMode) { _, newMode in
                AppServices.shared.setMode(newMode)
            }
        } header: {
            Text("App Mode")
        } footer: {
            Text(appMode == .demo
                 ? "Demo mode plays a scripted patient encounter with sample photos. No glasses, API key, or network access is used."
                 : "Real mode connects to your Meta AI glasses and calls the Anthropic API using the key below.")
        }
    }

    // MARK: - API key section

    private var apiKeySection: some View {
        Section {
            SecureField("sk-ant-api03-…", text: $apiKeyInput)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.system(.body, design: .monospaced))

            Button("Save Key") { saveKey() }
                .disabled(apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if hasStoredKey {
                Button("Clear Key", role: .destructive) {
                    showClearConfirmation = true
                }
            }
        } header: {
            Text("Anthropic API Key")
        } footer: {
            Text(hasStoredKey
                 ? "A key is currently stored in the iOS Keychain."
                 : "No key stored yet — Real mode note generation will fail until one is saved.")
        }
    }

    // MARK: - About section

    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: appVersionString)
        } header: {
            Text("About")
        }
    }

    // MARK: - Actions

    private func saveKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try KeychainService.shared.saveAPIKey(trimmed)
            apiKeyInput = ""
            hasStoredKey = KeychainService.shared.hasAPIKey()
            showSaveConfirmation = true
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func clearKey() {
        try? KeychainService.shared.deleteAPIKey()
        hasStoredKey = KeychainService.shared.hasAPIKey()
    }

    private var appVersionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(version) (\(build))"
    }
}

// MARK: - Preview

#Preview {
    SettingsView()
}
