//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// Jellyfin settings plus the MyTube library sync, which moved here from the feed.
struct MyTubeSettingsView: View {

    @State
    private var isSyncing = false

    @State
    private var syncErrorMessage: String?

    private func syncLibrary() {
        guard !isSyncing else { return }
        isSyncing = true

        Task { @MainActor in
            defer { isSyncing = false }
            do {
                try await MyTubeClient.shared.triggerScan()
                NotificationCenter.default.post(name: .myTubeFeedNeedsRefresh, object: nil)
            } catch {
                syncErrorMessage = error.localizedDescription
            }
        }
    }

    var body: some View {
        SettingsView()
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        syncLibrary()
                    } label: {
                        if isSyncing {
                            Label("Syncing...", systemImage: "arrow.triangle.2.circlepath")
                        } else {
                            Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(isSyncing)
                }
            }
            .alert("Sync failed", isPresented: Binding(
                get: { syncErrorMessage != nil },
                set: { if !$0 { syncErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {
                    syncErrorMessage = nil
                }
            } message: {
                Text(syncErrorMessage ?? "")
            }
    }
}
