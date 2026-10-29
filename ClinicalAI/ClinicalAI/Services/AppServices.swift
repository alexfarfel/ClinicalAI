// AppServices.swift
// ClinicalAI — Demo vs. Real Mode Switch and Service Factory
//
// Single source of truth for which pair of services (glasses + LLM) the whole app uses.
// Nothing else in the app should construct GlassesService()/LLMService() or
// MockGlassesService()/MockLLMService() directly — every View resolves its pair from
// `AppServices.shared` so the app can never end up running real glasses against the
// mock LLM (or vice versa).
//
// This is also the ONLY place that calls Wearables.configure() or touches
// Wearables.shared (see `wearables()`). Configure runs lazily — the first time (and only
// the first time, per process) Real mode is entered — never at app launch and never
// while the physician stays in Demo mode. This matters:
// Demo Mode must be usable on a phone with no Meta AI app installed and no glasses
// paired, so nothing on the Demo path may touch the MWDAT SDK at runtime. Demo mode
// never constructs a `GlassesService`, so that invariant holds automatically as long as
// `makeServicePair(for:)` below is the only place real services get constructed.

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

// MARK: - WearablesGate

/// Process-wide, lock-protected record of the one `Wearables.configure()` attempt.
/// Both outcomes are cached: a failed configure is never retried (and never silently
/// treated as success), so every later caller sees the same error instead of crashing
/// inside `Wearables.shared`.
private final class WearablesGate: @unchecked Sendable {
    static let shared = WearablesGate()

    private let lock = NSLock()
    private var outcome: Result<Void, Error>?

    func ensureConfigured() throws {
        lock.lock()
        defer { lock.unlock() }
        if outcome == nil {
            outcome = Result { try Wearables.configure() }
            switch outcome! {
            case .success:        print("ClinicalAI ✅ Wearables.configure() succeeded")
            case .failure(let e): print("ClinicalAI ⚠️ Wearables.configure() failed: \(e)")
            }
        }
        try outcome!.get()
    }
}

// MARK: - AppServices

/// Resolves the current `GlassesServiceProtocol` / `LLMServiceProtocol` pair for the
/// whole app, and is the only gateway to the Meta Wearables SDK.
///
/// Invariants:
///  - `Wearables.shared` is referenced in exactly one place (`wearables()` below), and
///    that place always runs `ensureConfigured()` first.
///  - `GlassesService` is only ever constructed with the SDK handle `wearables()` returns,
///    so it cannot exist before the SDK is configured.
///  - A Real-mode launch that crashes or fails to configure is rolled back to Demo on the
///    next launch (see the crash-loop safety net).
@Observable
@MainActor
final class AppServices {

    static let shared = AppServices()

    private(set) var mode: AppMode
    private(set) var glassesService: any GlassesServiceProtocol
    private(set) var llmService: any LLMServiceProtocol

    /// One-shot, user-facing explanation of why the app fell back to Demo mode. The root
    /// view shows it as an alert and clears it via `dismissNotice()`.
    private(set) var notice: String?

    // MARK: SDK access (the only door to MWDAT)

    /// Configures the SDK if that hasn't happened yet. Idempotent and thread-safe; throws
    /// the original `Wearables.configure()` error on every call after a failed attempt.
    nonisolated static func ensureConfigured() throws {
        try WearablesGate.shared.ensureConfigured()
    }

    /// The ONLY accessor for `Wearables.shared`. No other file may reference it.
    nonisolated static func wearables() throws -> any WearablesInterface {
        try ensureConfigured()
        return Wearables.shared
    }

    // MARK: Crash-loop safety net

    /// Set while a Real-mode launch is in flight; cleared by `markLaunchSucceeded()`.
    /// Still set at the next launch => the previous Real-mode launch never got going
    /// (crash, hang, or kill), so we fall back to Demo.
    private static let realLaunchPendingKey = "com.clinicalai.realLaunchPending"

    private init() {
        let defaults = UserDefaults.standard
        var stored = AppMode(rawValue: defaults.string(forKey: AppMode.storageKey) ?? "") ?? .notSet
        var startupNotice: String?

        if stored == .real, defaults.bool(forKey: Self.realLaunchPendingKey) {
            startupNotice = "The app didn't finish starting in Real mode last time, so it was switched back to Demo mode. You can try Real mode again in Settings."
            stored = .demo
        }

        let services = Self.makeServicePair(for: stored)
        mode = services.mode
        glassesService = services.glasses
        llmService = services.llm
        notice = startupNotice ?? services.notice
        Self.persist(mode, defaults: defaults)
    }

    /// Switches the app's active mode, rebuilding the service pair and persisting the
    /// choice. Safe to call repeatedly with the same mode (no-op). If Real mode can't be
    /// brought up, the app stays in (or returns to) Demo and `notice` explains why;
    /// callers should re-read `mode` rather than assume their request was honoured.
    func setMode(_ newMode: AppMode) {
        guard newMode != mode else { return }
        let services = Self.makeServicePair(for: newMode)
        mode = services.mode
        glassesService = services.glasses
        llmService = services.llm
        if let n = services.notice { notice = n }
        Self.persist(mode, defaults: .standard)
    }

    /// Call once Real mode has demonstrably come up (first registration state received).
    func markLaunchSucceeded() {
        UserDefaults.standard.set(false, forKey: Self.realLaunchPendingKey)
    }

    func dismissNotice() { notice = nil }

    // MARK: - Private

    private static func persist(_ mode: AppMode, defaults: UserDefaults) {
        defaults.set(mode.rawValue, forKey: AppMode.storageKey)
        defaults.set(mode == .real, forKey: realLaunchPendingKey)
        defaults.synchronize()   // the pending flag must hit disk before we can crash
    }

    private static func makeServicePair(for mode: AppMode) -> (
        mode: AppMode,
        glasses: any GlassesServiceProtocol,
        llm: any LLMServiceProtocol,
        notice: String?
    ) {
        switch mode {
        case .notSet, .demo:
            return (mode, MockGlassesService(), MockLLMService(), nil)
        case .real:
            do {
                // Configure first; GlassesService can't be built without the handle.
                let glasses = GlassesService(wearables: try wearables())
                return (.real, glasses, LLMService(), nil)
            } catch {
                return (.demo, MockGlassesService(), MockLLMService(),
                        "Couldn't start the Meta glasses SDK (\(error.localizedDescription)), so the app is using Demo mode. Check the Meta app ID and client token in the build configuration.")
            }
        }
    }
}
