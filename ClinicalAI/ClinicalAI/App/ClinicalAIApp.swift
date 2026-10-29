// ClinicalAIApp.swift
// ClinicalAI — App Entry Point
//
// Responsibilities at launch:
//   1. Show LaunchChoiceView ("Try Demo" / "Connect Glasses") until AppMode is chosen.
//   2. In Real mode only: lazily call Wearables.configure() via AppServices (NOT here,
//      and NOT at app init — see AppServices.ensureConfigured()), observe
//      registrationStateStream(), and show MetaAIRegistrationView when the app is not
//      yet registered with the Meta AI companion app (one-time physician setup).
//   3. In Real mode only: check whether an Anthropic API key is in the Keychain; show
//      setup if not.
//   4. In Real mode only: wire the scene's onOpenURL callback back to Wearables so the
//      deep-link callback from the Meta AI app is delivered to the SDK to complete
//      registration.
//
// Demo mode deliberately skips ALL of the above — it must launch cleanly on a phone
// with no Meta AI app installed and no glasses paired. See AppServices.swift and
// CLAUDE.md "Demo vs. Real mode" for the invariant this relies on: Demo mode never
// constructs a GlassesService instance, and this file never calls into MWDATCore
// unless `appMode == .real`.
//
// Registration flow (one-time physician setup, Real mode only):
//   a. SDK emits .available from registrationStateStream() → MetaAIRegistrationView appears.
//   b. Physician taps "Set Up in Meta AI" → AppServices.wearables().startRegistration() opens Meta AI.
//   c. Physician grants access in the Meta AI app and taps "Done".
//   d. Meta AI redirects to AppLinkURLScheme (com.farfelmed.ClinicalAI://).
//      iOS matches the scheme to CFBundleURLSchemes and calls onOpenURL — the app
//      comes to the foreground immediately with no Safari round-trip.
//   e. AppServices.wearables().handleUrl(_:) processes the callback URL.
//   f. SDK emits .registered → registration sheet dismisses automatically.
//   g. On the next startDiscovery(), the glasses appear in devicesStream().
//
// Two URL entry points are wired up:
//   • onOpenURL              — handles com.farfelmed.ClinicalAI:// (PRIMARY callback path)
//   • onContinueUserActivity — handles https:// Universal Links (retained as fallback;
//                              the Meta portal still lists the GitHub Pages URL for
//                              Apple's AASA verification, but it is not the active path)
//
// Reset flow (if registration appears stuck):
//   Tap "Force Re-register" → startUnregistration() then startRegistration().
//   This clears any cached credential state on the SDK side and re-opens Meta AI.
//
// RegistrationState cases (from MWDATCore swiftinterface):
//   .unavailable  — cannot register right now (Meta AI not installed, no internet)
//   .available    — not yet registered, ready to start
//   .registering  — handshake in progress (Meta AI app open, waiting for callback)
//   .registered   — setup complete; glasses can be discovered and connected

import MWDATCore
import SwiftUI

@main
struct ClinicalAIApp: App {

    /// The physician's mode choice, persisted across launches. `.notSet` shows
    /// LaunchChoiceView instead of the main app.
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .notSet

    init() {
        // Touch AppServices before any view reads the persisted mode: its init applies the
        // crash-loop safety net (resets a stuck Real mode to Demo) and rewrites the mode
        // key, which @AppStorage then picks up.
        _ = AppServices.shared
    }

    /// Tracks the current MWDAT registration state. Only ever populated in Real mode.
    /// Starts nil (stream not yet emitted); the .task below fills it on first emission.
    @State private var registrationState: RegistrationState? = nil

    /// Sheet is visible while registration is needed (.available) or in-flight (.registering).
    /// Dismissed automatically when the stream emits .registered. Always false in Demo mode.
    private var showRegistration: Bool {
        guard appMode == .real else { return false }
        switch registrationState {
        case .some(.unavailable), .some(.available), .some(.registering): return true
        default:                                     return false
        }
    }

    /// `true` when no API key is stored in the Keychain yet. Only meaningful (and only
    /// ever set) in Real mode — Demo mode needs no key and never shows this sheet.
    @State private var showAPIKeySetup: Bool = false

    var body: some Scene {
        WindowGroup {
            Group {
                if appMode == .notSet {
                    LaunchChoiceView()
                } else {
                    mainContent
                }
            }
            // ── Fallback-to-Demo notice (crash-loop safety net) ───────────────
            .modifier(DemoFallbackNotice())
        }
    }

    // MARK: - Main content (post mode-choice)

    private var mainContent: some View {
        ContentView()
            // ── Meta AI registration gate (Real mode only) ────────────────────
            .sheet(isPresented: .constant(showRegistration)) {
                MetaAIRegistrationView(
                    isRegistering: registrationState == .registering,
                    isUnavailable: registrationState == .unavailable,
                    onUseDemo: { AppServices.shared.setMode(.demo) },
                    onRegister: {
                        print("ClinicalAI 🔑 'Set Up in Meta AI' tapped — registrationState = \(String(describing: registrationState))")
                        Task {
                            do {
                                print("ClinicalAI 🔑 Calling startRegistration()…")
                                try await AppServices.wearables().startRegistration()
                                print("ClinicalAI 🔑 startRegistration() returned without error")
                            } catch {
                                print("ClinicalAI 🔑 startRegistration() failed: \(error)")
                            }
                        }
                    },
                    onReset: {
                        print("ClinicalAI 🔑 'Force Re-register' tapped — registrationState = \(String(describing: registrationState))")
                        Task {
                            do {
                                print("ClinicalAI 🔑 Calling startUnregistration()…")
                                try await AppServices.wearables().startUnregistration()
                                print("ClinicalAI 🔑 startUnregistration() complete — calling startRegistration()…")
                                try await AppServices.wearables().startRegistration()
                                print("ClinicalAI 🔑 startRegistration() returned without error after reset")
                            } catch {
                                print("ClinicalAI 🔑 reset flow failed: \(error)")
                            }
                        }
                    }
                )
            }
            // ── API key gate (Real mode only) ─────────────────────────────────
            .sheet(isPresented: $showAPIKeySetup) {
                APIKeySetupView {
                    showAPIKeySetup = false
                }
            }
            // ── Custom scheme handler (PRIMARY callback path, Real mode only) ─
            // AppLinkURLScheme = com.farfelmed.ClinicalAI:// in the MWDAT dict.
            // iOS matches this to CFBundleURLSchemes and delivers it here directly —
            // no Safari round-trip, no Associated Domains lookup required.
            .onOpenURL { url in
                guard appMode == .real else { return }
                print("ClinicalAI 🔗 onOpenURL (custom scheme): \(url)")
                Task {
                    do {
                        let handled = try await AppServices.wearables().handleUrl(url)
                        print("ClinicalAI 🔗 handleUrl returned: \(handled)")
                    } catch {
                        print("ClinicalAI 🔗 handleUrl failed for \(url): \(error)")
                    }
                }
            }
            // ── Universal Link handler (fallback path, Real mode only) ───────
            // Retained in case the Meta portal falls back to the https:// URL.
            // The Associated Domains entitlement keeps this path valid.
            .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { userActivity in
                guard appMode == .real, let url = userActivity.webpageURL else { return }
                print("ClinicalAI 🔗 onContinueUserActivity (Universal Link): \(url)")
                Task {
                    do {
                        let handled = try await AppServices.wearables().handleUrl(url)
                        print("ClinicalAI 🔗 handleUrl returned: \(handled)")
                    } catch {
                        print("ClinicalAI 🔗 handleUrl failed for \(url): \(error)")
                    }
                }
            }
            // ── Real-mode setup, restarted whenever appMode changes ───────────
            // task(id:) cancels and restarts this whenever appMode flips — this is what
            // makes "switch Demo → Real mid-session" configure the SDK and show the
            // right gates at the moment of the switch, not just at next launch.
            // In Demo mode this task returns immediately and touches NOTHING in
            // MWDATCore — not even the SDK accessor — satisfying the Demo-mode
            // no-MWDAT-at-runtime invariant.
            .task(id: appMode) {
                guard appMode == .real else { return }
                showAPIKeySetup = !KeychainService.shared.hasAPIKey()
                do {
                    for await state in try AppServices.wearables().registrationStateStream() {
                        print("ClinicalAI 🔑 registrationState → \(state)")
                        registrationState = state
                        AppServices.shared.markLaunchSucceeded()
                    }
                } catch {
                    // AppServices already fell back to Demo and posted a notice; nothing
                    // more to do here.
                    print("ClinicalAI ⚠️ Real-mode setup unavailable: \(error)")
                }
            }
    }
}

// MARK: - DemoFallbackNotice

/// Shows `AppServices.notice` once, as an alert. Lives in its own modifier so the
/// @Observable read happens inside a View body, where SwiftUI tracks it.
private struct DemoFallbackNotice: ViewModifier {
    /// Presentation is driven from @State after the view has appeared: an alert whose
    /// binding is already true on the very first render is silently dropped by SwiftUI.
    @State private var isPresented = false

    func body(content: Content) -> some View {
        let notice = AppServices.shared.notice
        content
            .task(id: notice) {
                isPresented = notice != nil
            }
            .alert("Switched to Demo Mode", isPresented: $isPresented) {
                Button("OK", role: .cancel) { AppServices.shared.dismissNotice() }
            } message: {
                Text(notice ?? "")
            }
    }
}

// MARK: - MetaAIRegistrationView

/// One-time setup sheet shown when the app is not yet registered with Meta AI.
///
/// Normal flow: tap "Set Up in Meta AI" → completes in Meta AI app → sheet auto-dismisses.
/// Reset flow:  tap "Force Re-register" → clears cached state → re-opens Meta AI.
private struct MetaAIRegistrationView: View {

    /// True while the SDK handshake is in progress (state == .registering).
    let isRegistering: Bool
    /// True when the SDK reports `.unavailable` (Meta AI app missing/unsupported, no Bluetooth).
    let isUnavailable: Bool
    let onUseDemo: () -> Void
    let onRegister: () -> Void
    let onReset: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 28) {
                Spacer(minLength: 0)

                Image(systemName: "eyeglasses")
                    .font(.system(size: 72, weight: .thin))
                    .foregroundStyle(.secondary)

                VStack(spacing: 8) {
                    Text("Connect Your Glasses")
                        .font(.title2.weight(.semibold))

                    Text(isUnavailable
                         ? "Glasses can't be used right now. Make sure the Meta AI app is installed, Bluetooth is on, and Developer Mode is enabled — or continue in Demo mode."
                         : "ClinicalAI needs to register with the Meta AI app before it can connect to your Ray-Ban Meta glasses. This one-time setup takes about 30 seconds.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                }

                Spacer()

                // While the handshake is in flight show a spinner so the
                // physician knows to switch to the Meta AI app.
                if isUnavailable {
                    Button(action: onUseDemo) {
                        Label("Use Demo Mode", systemImage: "play.circle.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 32)
                } else if isRegistering {
                    VStack(spacing: 12) {
                        ProgressView()
                            .scaleEffect(1.3)
                        Text("Waiting for Meta AI…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 32)
                } else {
                    VStack(spacing: 12) {
                        Button(action: onRegister) {
                            Label("Set Up in Meta AI", systemImage: "arrow.up.right.square")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 16)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .padding(.horizontal, 24)

                        // Reset clears any stale cached registration on the SDK side
                        // and forces a fresh trip through the Meta AI permission dialog.
                        Button(action: onReset) {
                            Text("Force Re-register")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 32)
                    }
                }
            }
            .padding(.horizontal, 16)
            .navigationTitle("Glasses Setup")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled()
    }
}
