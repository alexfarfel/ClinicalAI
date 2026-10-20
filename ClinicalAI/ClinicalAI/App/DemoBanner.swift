// DemoBanner.swift
// ClinicalAI — Persistent Demo Mode Disclosure Banner
//
// Applied via `.demoBanner()` to every top-level screen so there is never a moment in
// Demo mode where the UI looks indistinguishable from a real patient encounter.

import SwiftUI

struct DemoBanner: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "theatermasks.fill")
                .font(.caption2)
            Text("DEMO · simulated patient, no real data")
                .font(.caption2.weight(.semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .foregroundStyle(.white)
        .background(Color.orange)
    }
}

/// Reserves a thin strip at the top of the view for `DemoBanner`, shown only while
/// `AppMode` is `.demo`. Use on any screen reachable while in Demo mode — the root
/// content view, Settings, and any sheet presented outside that root's navigation stack
/// (sheets open their own presentation context and don't inherit an ancestor's
/// safeAreaInset).
private struct DemoBannerModifier: ViewModifier {
    @AppStorage(AppMode.storageKey) private var appMode: AppMode = .notSet

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if appMode == .demo {
                DemoBanner()
            }
        }
    }
}

extension View {
    func demoBanner() -> some View {
        modifier(DemoBannerModifier())
    }
}
