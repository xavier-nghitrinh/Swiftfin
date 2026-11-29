//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

/// Shared YouTube subscription state so search, channel, and playlist screens stay in sync.
@MainActor
final class MyTubeYouTubeSubscriptionStore: ObservableObject {

    static let shared = MyTubeYouTubeSubscriptionStore()

    @Published
    private(set) var subscriptions: [MyTubeYouTubeSubscription] = []

    private var hasLoaded = false

    private init() {}

    func isSubscribed(kind: String, sourceId: String) -> Bool {
        subscriptions.contains { $0.kind == kind && $0.sourceId == sourceId }
    }

    func load(force: Bool = false) async {
        guard force || !hasLoaded else { return }

        do {
            subscriptions = try await MyTubeClient.shared.getSubscriptions()
            hasLoaded = true
        } catch {
            print("MyTube subscriptions load failed: \(error.localizedDescription)")
        }
    }

    /// Applies the change optimistically and reverts it if the server call fails.
    func setSubscribed(
        _ subscribed: Bool,
        kind: String,
        sourceId: String,
        title: String,
        thumbnailUrl: String?,
        channelName: String?
    ) async throws {
        let previous = subscriptions

        if subscribed {
            subscriptions.append(MyTubeYouTubeSubscription(
                kind: kind,
                sourceId: sourceId,
                title: title,
                thumbnailUrl: thumbnailUrl,
                channelName: channelName
            ))
        } else {
            subscriptions.removeAll { $0.kind == kind && $0.sourceId == sourceId }
        }

        do {
            if subscribed {
                try await MyTubeClient.shared.subscribe(
                    kind: kind,
                    sourceId: sourceId,
                    title: title,
                    thumbnailUrl: thumbnailUrl,
                    channelName: channelName
                )
            } else {
                try await MyTubeClient.shared.unsubscribe(kind: kind, sourceId: sourceId)
            }
        } catch {
            subscriptions = previous
            throw error
        }
    }
}
