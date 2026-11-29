//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import SwiftUI

struct MyTubeYouTubeSubscribeButton: View {

    @ObservedObject
    private var store = MyTubeYouTubeSubscriptionStore.shared

    @State
    private var isWorking = false

    @State
    private var errorMessage: String?

    let kind: String
    let sourceId: String
    let title: String
    let thumbnailUrl: String?
    let channelName: String?

    private var isSubscribed: Bool {
        store.isSubscribed(kind: kind, sourceId: sourceId)
    }

    private func toggle() {
        guard !isWorking else { return }
        isWorking = true
        let target = !isSubscribed

        Task { @MainActor in
            defer { isWorking = false }
            do {
                try await store.setSubscribed(
                    target,
                    kind: kind,
                    sourceId: sourceId,
                    title: title,
                    thumbnailUrl: thumbnailUrl,
                    channelName: channelName
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    var body: some View {
        Button(action: toggle) {
            Label(
                isSubscribed ? "Subscribed" : (kind == "playlist" ? "Add to Music" : "Subscribe"),
                systemImage: isSubscribed ? "checkmark" : "plus"
            )
            .font(.callout)
            .fontWeight(.semibold)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .buttonStyle(.borderedProminent)
        .tint(isSubscribed ? Color.red : Color(white: 0.25))
        .disabled(isWorking)
        .alert("MyTube", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                errorMessage = nil
            }
        } message: {
            Text(errorMessage ?? "")
        }
    }
}
