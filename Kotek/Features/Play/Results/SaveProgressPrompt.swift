//
//  SaveProgressPrompt.swift
//  Kotek
//
//  The one-time "keep this" ask for guests, over the results screen.
//

import SwiftUI

struct SaveProgressPrompt: View {
    @Environment(AppState.self) private var app

    var body: some View {
        LinkAccountPrompt(
            title: app.lastSetRecord ? "New record — keep it?" : "Keep your progress?",
            message: "As a guest, only this device can open your gangsa and records. Sign in to keep them if you delete the app or change phones.",
            origin: .results
        ) {
            app.dismissSavePrompt()
        }
    }
}
