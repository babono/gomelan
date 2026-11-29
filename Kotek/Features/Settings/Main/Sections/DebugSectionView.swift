//
//  DebugSectionView.swift
//  Kotek
//
//  Settings card providing shortcuts to developer and diagnostic test screens.
//

import SwiftUI

struct DebugSectionView: View {
    let app: AppState
    /// How much earlier than the reported output latency the app's sounds
    /// go out (`CuePlayer.extraLeadMs`). Read at the start of each pass.
    @State private var extraLeadMs = CuePlayer.extraLeadMs

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Sound ahead of the notes")
                        .font(.sans(14, weight: .semibold))
                        .foregroundStyle(Theme.cream)
                    Spacer()
                    // A reading, not prose: not translated.
                    Text(verbatim: "+\(Int(extraLeadMs)) ms")
                        .font(.sans(14).monospacedDigit())
                        .foregroundStyle(Theme.cream.opacity(0.7))
                }
                Slider(value: $extraLeadMs, in: 0 ... 200, step: 10)
                    .tint(Theme.primary)
                    .onChange(of: extraLeadMs) { _, ms in Defaults.set(CuePlayer.extraLeadKey, ms) }
                Text("Raise it if the bilah sound after their notes land, lower it if before.")
                    .font(.sans(12))
                    .foregroundStyle(Theme.cream.opacity(0.6))
            }
            FlowLayout(spacing: 10) {
                AppButton(title: "Test Sensors", systemImage: "sensor.tag.radiowaves.forward", size: .compact) {
                    app.openSensorTest()
                }
                #if DEBUG
                    AppButton(title: "View Mock Results", systemImage: "chart.line.uptrend.xyaxis", size: .compact) {
                        app.openMockResults()
                    }
                    // The add-shared-kotekan screen in each state, no link needed.
                    AppButton(title: "Share: regular", systemImage: "link", size: .compact) {
                        app.openSharePreview(.regular)
                    }
                    AppButton(title: "Share: no gangsa", systemImage: "link", size: .compact) {
                        app.openSharePreview(.noGangsa)
                    }
                    AppButton(title: "Share: broken link", systemImage: "exclamationmark.triangle", size: .compact) {
                        app.openSharePreview(.brokenLink)
                    }
                    AppButton(title: "Share: sign in with Apple", systemImage: "apple.logo", size: .compact) {
                        app.openSharePreview(.signIn)
                    }
                #endif
            }
        }
    }
}
