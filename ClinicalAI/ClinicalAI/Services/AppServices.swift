// AppServices.swift
// ClinicalAI — Demo vs. Real Mode Switch and Service Factory
//
// Single source of truth for which pair of services (glasses + LLM) the whole app uses.
// Nothing else in the app should construct GlassesService()/LLMService() or
// MockGlassesService()/MockLLMService() directly — every View resolves its pair from
// `AppServices.shared` so the app can never end up running real glasses against the
// mock LLM (or vice versa).
//
// This is also the ONLY place that calls Wearables.configure(). It is called lazily —
// the first time (and only the first time, per process) the app enters Real mode —
// never at app launch and never while the physician stays in Demo mode. This matters:
// Demo Mode must be usable on a phone with no Meta AI app installed and no glasses
// paired, so nothing on the Demo path may touch the MWDAT SDK at runtime. Demo mode
// never constructs a `GlassesService` instance (which itself touches `Wearables.shared`
// at init), so that invariant holds automatically as long as `makeServicePair(for:)`
// below is the only place real services get constructed.

import Foundation
import MWDATCore

// MARK: - AppMode

/// Whether the app is running the scripted Demo experience or driving real hardware/API calls.
///
/// `.notSet` is the state before the physician has made a choice on the launch screen.
/// Persisted via `@AppStorage(AppMode.storageKey)` so the choice survives relaunches.
enum AppMode: String, CaseIterable, Sendable {
    case notSet
    case demo
    case real

    static let storageKey = "com.clinicalai.appMode"
}

// MARK: - AppServices

/// Resolves the current `GlassesServiceProtocol` / `LLMServiceProtocol` pair for the
/// whole app, and owns the one-time, lazy `Wearables.configure()` call for Real mode.
@MainActor
final class AppServices {

    static let shared = AppServices()

    private(set) var mode: AppMode
    private(set) var glassesService: any GlassesServiceProtocol
    private(set) var llmService: any LLMServiceProtocol

    /// Guards Wearables.configure() so it only ever runs once per process, no matter how
    /// many times the physician switches modes in Settings.
    private var didConfigureWearables = false

    private init() {
        let stored = AppMode(rawValue: UserDefaults.standard.string(forKey: AppMode.storageKey) ?? "")
            ?? .notSet
        mode = stored
        (glassesService, llmService) = Self.makeServicePair(for: stored)
        if stored == .real {
            configureWearablesIfNeeded()
        }
    }

    /// Switches the app's active mode, rebuilding the service pair and persisting the
    /// choice. Safe to call repeatedly with the same mode (no-op).
    ///
    /// Call this from the launch screen ("Try Demo" / "Connect Glasses") and from the
    /// Settings mode switch — those are the only two places a mode change originates.
    func setMode(_ newMode: AppMode) {
        guard newMode != mode else { return }
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: AppMode.storageKey)
        (glassesService, llmService) = Self.makeServicePair(for: newMode)
        if newMode == .real {
            // Covers the "switched Demo → Real mid-session" case — configure happens
            // right here, at the moment of the switch, not retroactively at next launch.
            configureWearablesIfNeeded()
        }
    }

    /// Configures the Meta Wearables SDK exactly once per process. No-op on every call
    /// after the first. Only ever called when `mode == .real` (see init and setMode above).
    func configureWearablesIfNeeded() {
        guard !didConfigureWearables else { return }
        didConfigureWearables = true
        do {
            try Wearables.configure()
            print("ClinicalAI ✅ Wearables.configure() succeeded (lazy, Real mode)")
        } catch {
            print("ClinicalAI ⚠️ Wearables.configure() failed: \(error)")
            print("ClinicalAI ⚠️ Check Info.plist MWDAT dict and Secrets.xcconfig values.")
        }
    }

    // MARK: - Private

    private static func makeServicePair(
        for mode: AppMode
    ) -> (any GlassesServiceProtocol, any LLMServiceProtocol) {
        switch mode {
        case .notSet, .demo:
            return (MockGlassesService(), MockLLMService())
        case .real:
            return (GlassesService(), LLMService())
        }
    }
}
