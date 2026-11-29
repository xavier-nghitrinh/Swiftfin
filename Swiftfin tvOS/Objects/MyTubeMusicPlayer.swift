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

    private let player = AVPlayer()
    private var endObserver: NSObjectProtocol?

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
        removeEndObserver()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        currentIndex = nil
        queue = []
    }

    private func start(at index: Int) {
        let track = queue[index]

        guard let url = MyTubeClient.shared.resolve(track.streamUrl) else {
            stop()
            return
        }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)

        removeEndObserver()
        let item = AVPlayerItem(url: url)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.next() }
        }

        currentIndex = index
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true

        let trackId = track.id
        Task { try? await MyTubeClient.shared.recordMusicPlay(trackId: trackId) }
    }

    private func removeEndObserver() {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
    }
}
