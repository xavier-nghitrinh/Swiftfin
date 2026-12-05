//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVFoundation
import Foundation

/// Playback position, kept apart from the player so the song lists don't redraw every tick.
@MainActor
final class MyTubeMusicClock: ObservableObject {

    @Published
    fileprivate(set) var time: Double = 0

    @Published
    fileprivate(set) var duration: Double = 0

    var fraction: Double {
        duration > 0 ? min(max(time / duration, 0), 1) : 0
    }
}

/// Owns the single audio player used by the MyTube music tab.
@MainActor
final class MyTubeMusicPlayer: ObservableObject {

    static let shared = MyTubeMusicPlayer()

    let clock = MyTubeMusicClock()

    @Published
    private(set) var queue: [MyTubeMusicTrack] = []

    @Published
    private(set) var currentIndex: Int?

    @Published
    private(set) var isPlaying = false

    /// Set when the current track cannot load or play; the track stays current so playback can be retried.
    @Published
    private(set) var errorMessage: String?

    /// The full-screen lyrics and waveform view over the music screens. Shown when a song is chosen.
    @Published
    var isNowPlayingVisible = false

    /// True while the similar songs for the current track are loading.
    @Published
    private(set) var isRadioLoading = false

    /// True while the similar songs replace the upcoming queue.
    @Published
    private(set) var isRadioOn = false

    /// Set when the similar songs cannot load or the song has none.
    @Published
    private(set) var radioError: String?

    /// The upcoming queue saved when radio turned on, restored when it turns off.
    private var upcomingBeforeRadio: [MyTubeMusicTrack] = []

    /// Bumped whenever the queue or radio state resets, so a late radio response is ignored.
    private var radioGeneration = 0

    private let player = AVPlayer()
    private var isUsingFallback = false
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    var currentTrack: MyTubeMusicTrack? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    /// The song that plays after the current one, if there is one.
    var nextTrack: MyTubeMusicTrack? {
        guard let currentIndex, queue.indices.contains(currentIndex + 1) else { return nil }
        return queue[currentIndex + 1]
    }

    /// After a failed track, the play button retries that track. A radio track shows an hourglass while it imports.
    var playPauseSymbol: String {
        if errorMessage != nil { return "arrow.clockwise" }
        if currentTrack?.needsImport == true { return "hourglass" }
        return isPlaying ? "pause.fill" : "play.fill"
    }

    private init() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor [weak self] in self?.tick(seconds) }
        }
    }

    private func tick(_ seconds: Double) {
        guard currentTrack != nil else { return }

        clock.time = seconds.isFinite ? max(seconds, 0) : 0

        let itemDuration = player.currentItem?.duration.seconds ?? 0
        clock.duration = itemDuration.isFinite && itemDuration > 0 ? itemDuration : (currentTrack?.duration ?? 0)
    }

    func play(at index: Int, in tracks: [MyTubeMusicTrack]) {
        guard tracks.indices.contains(index) else { return }
        resetRadio()
        queue = tracks
        start(at: index)
        isNowPlayingVisible = true
    }

    /// Plays a whole list from the top, or in random order, then carries on to the next track.
    func play(_ tracks: [MyTubeMusicTrack], shuffled: Bool) {
        guard !tracks.isEmpty else { return }
        resetRadio()
        queue = shuffled ? tracks.shuffled() : tracks
        start(at: 0)
        isNowPlayingVisible = true
    }

    func togglePlayback() {
        guard let track = currentTrack else { return }
        if errorMessage != nil, let currentIndex {
            start(at: currentIndex)
            return
        }
        // A radio track has no audio until its import finishes.
        guard !track.needsImport else { return }
        if isPlaying {
            player.pause()
        } else {
            player.play()
        }
        isPlaying.toggle()
    }

    /// Replaces the songs after the current one with YouTube's similar songs. Turning it off restores the queue it replaced.
    func toggleRadio() {
        guard let currentIndex, let seed = currentTrack, !isRadioLoading else { return }

        if isRadioOn {
            queue = Array(queue.prefix(currentIndex + 1)) + upcomingBeforeRadio
            resetRadio()
            return
        }

        radioError = nil
        isRadioLoading = true
        let generation = radioGeneration
        Task { [weak self] in
            let cards = try? await MyTubeClient.shared.getMusicRadio(videoId: seed.id)

            guard let self, generation == self.radioGeneration else { return }
            self.isRadioLoading = false

            // The song changed while the list loaded, so the list no longer fits.
            guard self.currentIndex == currentIndex, self.currentTrack?.id == seed.id else { return }
            guard let cards else {
                self.radioError = "Couldn't load radio"
                return
            }
            guard !cards.isEmpty else {
                self.radioError = "No similar songs found"
                return
            }

            self.upcomingBeforeRadio = Array(self.queue.dropFirst(currentIndex + 1))
            self.queue = Array(self.queue.prefix(currentIndex + 1)) + cards.map(MyTubeMusicTrack.init(radioCard:))
            self.isRadioOn = true
        }
    }

    func pause() {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
        isNowPlayingVisible = false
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
        resetRadio()
        currentIndex = nil
        queue = []
        isNowPlayingVisible = false
        clock.time = 0
        clock.duration = 0
    }

    private func resetRadio() {
        radioGeneration += 1
        isRadioLoading = false
        isRadioOn = false
        radioError = nil
        upcomingBeforeRadio = []
    }

    private func start(at index: Int, useFallback: Bool = false) {
        let track = queue[index]
        currentIndex = index
        errorMessage = nil
        isUsingFallback = useFallback
        clock.time = 0
        clock.duration = track.duration

        if track.needsImport {
            importThenStart(at: index)
            return
        }

        let path = useFallback ? Self.fallbackStreamPath(for: track.streamUrl) : track.streamUrl
        guard let url = MyTubeClient.shared.resolve(path) else {
            fail("Couldn't build a stream URL for \(track.title)", item: nil)
            return
        }

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)

        removeItemObservers()
        let item = AVPlayerItem(url: url)
        statusObservation = item.observe(\.status, options: [.new]) { item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "Playback failed"
            Task { @MainActor [weak self, weak item] in self?.fail(message, item: item) }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self, weak item] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let message = error?.localizedDescription ?? "Playback failed"
            Task { @MainActor [weak self] in self?.fail(message, item: item) }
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

        if !useFallback {
            let trackId = track.id
            Task { try? await MyTubeClient.shared.recordMusicPlay(trackId: trackId) }
        }
    }

    /// The audio-only HLS stream is not accepted by every AVPlayer build (CoreMediaErrorDomain -12642).
    /// Video playback uses the regular HLS master, so retry through its lowest video rendition and play only the audio.
    private static func fallbackStreamPath(for streamUrl: String?) -> String? {
        guard let streamUrl, streamUrl.contains("/audio.m3u8") else { return nil }

        let master = streamUrl.replacingOccurrences(of: "/audio.m3u8", with: "/master.m3u8")
        return master + (master.contains("?") ? "&" : "?") + "height=144"
    }

    /// Saves a radio track to the library, then plays it. A failed import shows an error that the play button can retry.
    private func importThenStart(at index: Int) {
        let track = queue[index]
        removeItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false

        Task { [weak self] in
            do {
                try await MyTubeClient.shared.importYouTubeVideo(videoId: track.id)
            } catch {
                guard let self, self.currentIndex == index else { return }
                self.showFailure("Couldn't load \(track.title)")
                return
            }

            // The listener may have skipped past this track, or a retry may have finished first.
            guard let self, self.currentIndex == index, self.queue.indices.contains(index),
                  self.queue[index].id == track.id, self.queue[index].needsImport else { return }
            self.queue[index].needsImport = false
            self.start(at: index)
        }
    }

    private func fail(_ message: String, item: AVPlayerItem?) {
        // Ignore late failures from an item that has already been replaced.
        if let item, item !== player.currentItem { return }

        if !isUsingFallback,
           let currentIndex,
           queue.indices.contains(currentIndex),
           Self.fallbackStreamPath(for: queue[currentIndex].streamUrl) != nil {
            start(at: currentIndex, useFallback: true)
            return
        }

        showFailure(message)
    }

    private func showFailure(_ message: String) {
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
