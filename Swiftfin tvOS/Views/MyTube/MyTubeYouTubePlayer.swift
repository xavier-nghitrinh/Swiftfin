//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import AVFoundation
import AVKit
import SwiftUI
import UIKit

struct MyTubeYouTubeLaunch: Identifiable {

    let id = UUID()
    let videoId: String
}

@MainActor
final class MyTubeYouTubePresenter: ObservableObject {

    static let shared = MyTubeYouTubePresenter()

    @Published
    var launch: MyTubeYouTubeLaunch?

    private init() {}

    func play(videoId: String) {
        MyTubeMusicPlayer.shared.pause()
        launch = MyTubeYouTubeLaunch(videoId: videoId)
    }
}

@MainActor
final class MyTubeYouTubePlayerModel: ObservableObject {

    let videoId: String
    let player = AVPlayer()

    @Published
    private(set) var isLoading = true

    @Published
    private(set) var errorMessage: String?

    @Published
    private(set) var playback: MyTubeYouTubePlayback?

    @Published
    private(set) var subtitleText: String?

    /// Bumped when menu-relevant state changes so the representable only rebuilds transport menus when needed.
    @Published
    private(set) var menuVersion = 0

    private(set) var selectedSubtitleIndex: String?

    private var cues: [MyTubeVTTCue] = []
    private var pendingSeek: Double?
    private var lastReportedPosition: Double = 0
    private var didStop = false
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?

    init(videoId: String) {
        self.videoId = videoId

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = cmSeconds(time)
            Task { @MainActor [weak self] in self?.tick(seconds) }
        }
    }

    func load() async {
        guard playback == nil, !didStop else { return }

        isLoading = true
        do {
            let info = try await MyTubeClient.shared.getPlayback(videoId: videoId)
            apply(info, startAt: info.watched ? 0 : info.playbackPosition)
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    func setQuality(_ quality: String, audio: String?) async {
        await reload(quality: quality, audio: audio)
    }

    func setAudio(_ audio: String, quality: String?) async {
        await reload(quality: quality, audio: audio)
    }

    func chooseQuality(_ quality: String) {
        Task { await setQuality(quality, audio: playback?.selectedAudioIndex) }
    }

    func chooseAudio(_ audio: String) {
        let current = playback?.currentQuality ?? "auto"
        Task { await setAudio(audio, quality: Self.qualityParameter(for: current)) }
    }

    func chooseSubtitle(_ track: MyTubeYouTubeSubtitle?) {
        Task { await selectSubtitle(track) }
    }

    func selectSubtitle(_ track: MyTubeYouTubeSubtitle?) async {
        selectedSubtitleIndex = track?.index
        menuVersion += 1
        cues = []
        subtitleText = nil

        guard let track, let url = MyTubeClient.shared.resolve(track.url) else { return }

        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard selectedSubtitleIndex == track.index else { return }
            cues = MyTubeVTTParser.parse(String(decoding: data, as: UTF8.self))
        } catch {
            selectedSubtitleIndex = nil
            menuVersion += 1
        }
    }

    /// Stops playback, saves the final position, and refreshes the feed. Safe to call more than once.
    func stop() {
        guard !didStop else { return }
        didStop = true

        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        statusObservation = nil

        let shouldReport = playback != nil && !isLoading
        let position = cmSeconds(player.currentTime())
        let duration = currentDuration
        let id = videoId

        player.pause()
        player.replaceCurrentItem(with: nil)

        Task {
            if shouldReport {
                await MyTubeClient.shared.reportProgress(videoId: id, position: position, duration: duration)
            }
            NotificationCenter.default.post(name: .myTubeFeedNeedsRefresh, object: nil)
        }
    }

    func transportMenuItems() -> [UIMenuElement] {
        guard let playback else { return [] }

        var items: [UIMenuElement] = []
        let audio = playback.selectedAudioIndex
        let qualityParameter = Self.qualityParameter(for: playback.currentQuality)

        if !playback.qualities.isEmpty {
            let actions = playback.qualities.map { quality in
                UIAction(title: quality.label, state: quality.isActive ? .on : .off) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.setQuality(quality.id, audio: audio) }
                }
            }
            items.append(UIMenu(title: "Quality", children: actions))
        }

        if playback.audioTracks.count > 1 {
            let actions = playback.audioTracks.map { track in
                UIAction(
                    title: track.title ?? track.language ?? track.index,
                    state: track.index == audio ? .on : .off
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.setAudio(track.index, quality: qualityParameter) }
                }
            }
            items.append(UIMenu(title: "Audio", children: actions))
        }

        if !playback.subtitles.isEmpty {
            var actions = [
                UIAction(title: "Off", state: selectedSubtitleIndex == nil ? .on : .off) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.selectSubtitle(nil) }
                }
            ]
            actions += playback.subtitles.map { track in
                UIAction(
                    title: track.title ?? track.language ?? track.index,
                    state: track.index == selectedSubtitleIndex ? .on : .off
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.selectSubtitle(track) }
                }
            }
            items.append(UIMenu(title: "Subtitles", children: actions))
        }

        return items
    }

    private var currentDuration: Double {
        guard let item = player.currentItem else { return 0 }
        return cmSeconds(item.duration)
    }

    private func apply(_ info: MyTubeYouTubePlayback, startAt: Double?) {
        guard !didStop else { return }

        guard let url = MyTubeClient.shared.resolve(info.hlsIosUrl ?? info.hlsUrl) else {
            isLoading = false
            errorMessage = "This video has no playable stream."
            return
        }

        playback = info
        menuVersion += 1
        pendingSeek = startAt
        lastReportedPosition = startAt ?? 0

        let item = AVPlayerItem(url: url)
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription
            Task { @MainActor [weak self] in self?.handleItemStatus(status, message: message) }
        }
        player.replaceCurrentItem(with: item)
    }

    private func reload(quality: String?, audio: String?) async {
        let resumeAt = cmSeconds(player.currentTime())
        isLoading = true

        do {
            let info = try await MyTubeClient.shared.getPlayback(videoId: videoId, quality: quality, audioStreamIndex: audio)
            apply(info, startAt: resumeAt)
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func handleItemStatus(_ status: AVPlayerItem.Status, message: String?) {
        guard !didStop else { return }

        switch status {
        case .readyToPlay:
            isLoading = false
            if let seek = pendingSeek, seek > 1 {
                player.seek(to: CMTime(seconds: seek, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            pendingSeek = nil
            player.play()
        case .failed:
            isLoading = false
            errorMessage = message ?? "Playback failed."
        default:
            break
        }
    }

    private func tick(_ seconds: Double) {
        guard !didStop else { return }

        updateSubtitle(at: seconds)

        guard !isLoading, playback != nil, abs(seconds - lastReportedPosition) >= 5 else { return }
        lastReportedPosition = seconds

        let id = videoId
        let duration = currentDuration
        Task { await MyTubeClient.shared.reportProgress(videoId: id, position: seconds, duration: duration) }
    }

    private func updateSubtitle(at seconds: Double) {
        let text = cues.first { $0.start <= seconds && seconds < $0.end }?.text
        if text != subtitleText {
            subtitleText = text
        }
    }

    /// Only `auto` and `NNNp` are valid quality parameters. Other current values (`direct`, `audio_only`) are not.
    private static func qualityParameter(for current: String) -> String? {
        current == "auto" || current.hasSuffix("p") ? current : nil
    }
}

private func cmSeconds(_ time: CMTime) -> Double {
    let seconds = time.seconds
    return seconds.isFinite ? seconds : 0
}

private struct MyTubeVTTCue {

    let start: Double
    let end: Double
    let text: String
}

private enum MyTubeVTTParser {

    static func parse(_ source: String) -> [MyTubeVTTCue] {
        let blocks = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n")

        return blocks.compactMap { block -> MyTubeVTTCue? in
            let lines = block.components(separatedBy: "\n")
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }

            let parts = lines[timingIndex].components(separatedBy: "-->")
            guard parts.count == 2, let start = seconds(parts[0]), let end = seconds(parts[1]) else { return nil }

            let text = lines[(timingIndex + 1)...]
                .joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !text.isEmpty else { return nil }
            return MyTubeVTTCue(start: start, end: end, text: text)
        }
    }

    /// Accepts `HH:MM:SS.mmm` or `MM:SS.mmm`, ignoring any cue settings after the timestamp.
    private static func seconds(_ raw: String) -> Double? {
        let token = raw.trimmingCharacters(in: .whitespaces).components(separatedBy: " ").first ?? ""
        let parts = token.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var total = 0.0
        for part in parts {
            guard let value = Double(part.replacingOccurrences(of: ",", with: ".")) else { return nil }
            total = total * 60 + value
        }
        return total
    }
}

/// Audio, subtitle, and quality choices shown in the swipe-down info panel, where tvOS users look for them.
private struct MyTubeYouTubeTrackPanel: View {

    @ObservedObject
    var model: MyTubeYouTubePlayerModel

    var body: some View {
        ScrollView {
            if let playback = model.playback {
                VStack(alignment: .leading, spacing: 40) {
                    if playback.audioTracks.count > 1 {
                        trackSection("Audio") {
                            ForEach(playback.audioTracks) { track in
                                choiceButton(
                                    track.title ?? track.language ?? track.index,
                                    isSelected: track.index == playback.selectedAudioIndex
                                ) {
                                    model.chooseAudio(track.index)
                                }
                            }
                        }
                    }

                    if !playback.subtitles.isEmpty {
                        trackSection("Subtitles") {
                            choiceButton("Off", isSelected: model.selectedSubtitleIndex == nil) {
                                model.chooseSubtitle(nil)
                            }

                            ForEach(playback.subtitles) { track in
                                choiceButton(
                                    track.title ?? track.language ?? track.index,
                                    isSelected: track.index == model.selectedSubtitleIndex
                                ) {
                                    model.chooseSubtitle(track)
                                }
                            }
                        }
                    }

                    if !playback.qualities.isEmpty {
                        trackSection("Quality") {
                            ForEach(playback.qualities) { quality in
                                choiceButton(quality.label, isSelected: quality.isActive) {
                                    model.chooseQuality(quality.id)
                                }
                            }
                        }
                    }
                }
                .padding(60)
            }
        }
    }

    private func trackSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func choiceButton(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark")
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct MyTubeYouTubeAVPlayer: UIViewControllerRepresentable {

    let model: MyTubeYouTubePlayerModel

    final class Coordinator {
        var menuVersion = -1
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = model.player

        let panel = UIHostingController(rootView: MyTubeYouTubeTrackPanel(model: model))
        panel.title = "Audio & Subtitles"
        controller.customInfoViewControllers = [panel]

        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        guard context.coordinator.menuVersion != model.menuVersion else { return }
        context.coordinator.menuVersion = model.menuVersion
        controller.transportBarCustomMenuItems = model.transportMenuItems()
    }
}

struct MyTubeYouTubePlayerView: View {

    @Environment(\.dismiss)
    private var dismiss

    @StateObject
    private var model: MyTubeYouTubePlayerModel

    init(videoId: String) {
        _model = StateObject(wrappedValue: MyTubeYouTubePlayerModel(videoId: videoId))
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let errorMessage = model.errorMessage {
                VStack(spacing: 20) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 60))
                        .foregroundStyle(.yellow)
                    Text(errorMessage)
                        .font(.title3)
                    Button("Close") {
                        dismiss()
                    }
                }
            } else {
                MyTubeYouTubeAVPlayer(model: model)
                    .ignoresSafeArea()

                if model.isLoading {
                    ProgressView()
                        .scaleEffect(2)
                }

                if let subtitle = model.subtitleText {
                    Text(subtitle)
                        .font(.title3)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 80)
                        .padding(.vertical, 12)
                        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.bottom, 140)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        .allowsHitTesting(false)
                }
            }
        }
        .onExitCommand {
            dismiss()
        }
        .task {
            await model.load()
        }
        .onDisappear {
            model.stop()
        }
    }
}
