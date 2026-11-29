//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVFoundation
import Foundation

/// Owns the single audio player used by the MyTube music tab.
@MainActor
final class MyTubeMusicPlayer: ObservableObject {

    static let shared = MyTubeMusicPlayer()

    @Published
    private(set) var queue: [MyTubeMusicTrack] = []

    @Published
    private(set) var currentIndex: Int?

    @Published
    private(set) var isPlaying = false

    /// Set when the current track cannot load or play; the track stays current so playback can be retried.
    @Published
    private(set) var errorMessage: String?

    private let player = AVPlayer()
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    var currentTrack: MyTubeMusicTrack? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    private init() {}

    func play(at index: Int, in tracks: [MyTubeMusicTrack]) {
        guard tracks.indices.contains(index) else { return }
        queue = tracks
        start(at: index)
    }

    func togglePlayback() {
        guard currentTrack != nil else { return }
        if errorMessage != nil, let currentIndex {
            start(at: currentIndex)
            return
        }
        if isPlaying {
            player.pause()
        } else {
            player.play()
        }
        isPlaying.toggle()
    }

    func pause() {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
    }

    func next() {
        guard let currentIndex else { return }
        if queue.indices.contains(currentIndex + 1) {
            start(at: currentIndex + 1)
        } else {
            stop()
        }
    }

    func previous() {
        guard let currentIndex else { return }
        start(at: max(currentIndex - 1, 0))
    }

    func stop() {
        removeItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        errorMessage = nil
        currentIndex = nil
        queue = []
    }

    private func start(at index: Int) {
        let track = queue[index]
        currentIndex = index
        errorMessage = nil

        guard let url = MyTubeClient.shared.resolve(track.streamUrl) else {
            fail("Couldn't build a stream URL for \(track.title)")
            return
        }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)

        removeItemObservers()
        let item = AVPlayerItem(url: url)
        statusObservation = item.observe(\.status, options: [.new]) { item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "Playback failed"
            Task { @MainActor [weak self] in self?.fail(message) }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let message = error?.localizedDescription ?? "Playback failed"
            Task { @MainActor [weak self] in self?.fail(message) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.next() }
        }

        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true

        let trackId = track.id
        Task { try? await MyTubeClient.shared.recordMusicPlay(trackId: trackId) }
    }

    private func fail(_ message: String) {
        player.pause()
        isPlaying = false
        errorMessage = message
    }

    private func removeItemObservers() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let failureObserver {
            NotificationCenter.default.removeObserver(failureObserver)
            self.failureObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
    }
}
