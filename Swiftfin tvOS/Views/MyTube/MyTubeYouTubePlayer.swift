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

struct MyTubeYouTubeAudioChoice: Identifiable {

    let track: MyTubeYouTubeAudioTrack
    let title: String

    var id: String { track.index }
}

struct MyTubeYouTubeSubtitleChoice: Identifiable {

    let track: MyTubeYouTubeSubtitle
    let title: String

    var id: String { track.index }
}

/// YouTube lists a track per language (often hundreds of auto-translated subtitles).
/// Only the original, English, and Vietnamese ones are offered.
enum MyTubeYouTubeTrackFilter {

    static func audio(_ tracks: [MyTubeYouTubeAudioTrack], selected: String?) -> [MyTubeYouTubeAudioChoice] {
        func text(_ track: MyTubeYouTubeAudioTrack) -> String {
            (track.title ?? "").lowercased()
        }

        let original = tracks.first(where: \.isDefault) ?? tracks.first { text($0).contains("original") }
        let english = tracks.first {
            $0.index != original?.index && isLanguage($0.language, text($0), "en", "english")
        }
        let vietnamese = tracks.first {
            $0.index != original?.index && isLanguage($0.language, text($0), "vi", "vietnam")
        }

        var picked = [original, english, vietnamese].compactMap { $0 }
        if let selected, !picked.contains(where: { $0.index == selected }),
           let current = tracks.first(where: { $0.index == selected }) {
            picked.append(current)
        }
        if picked.isEmpty, let first = tracks.first {
            picked = [first]
        }

        return picked.map { track in
            let name = track.title ?? track.language ?? track.index
            let isOriginal = track.index == original?.index && !name.lowercased().contains("original")
            return MyTubeYouTubeAudioChoice(track: track, title: isOriginal ? "\(name) (original)" : name)
        }
    }

    static func subtitles(_ tracks: [MyTubeYouTubeSubtitle], selected: String?) -> [MyTubeYouTubeSubtitleChoice] {
        func isAuto(_ track: MyTubeYouTubeSubtitle) -> Bool {
            (track.title ?? "").lowercased().contains("(auto)")
        }

        func isOriginal(_ track: MyTubeYouTubeSubtitle) -> Bool {
            (track.language ?? "").lowercased().contains("orig") || (track.title ?? "").lowercased().contains("original")
        }

        // Manually written subtitles win over automatic ones.
        let manualFirst = tracks.filter { !isAuto($0) } + tracks.filter(isAuto)

        let original = manualFirst.first(where: isOriginal)
        let english = manualFirst.first {
            !isOriginal($0) && isLanguage($0.language, ($0.title ?? "").lowercased(), "en", "english")
        }
        let vietnamese = manualFirst.first {
            !isOriginal($0) && isLanguage($0.language, ($0.title ?? "").lowercased(), "vi", "vietnam")
        }

        var picked = [original, english, vietnamese].compactMap { $0 }
        if let selected, !picked.contains(where: { $0.index == selected }),
           let current = tracks.first(where: { $0.index == selected }) {
            picked.append(current)
        }

        return picked.map { track in
            let name = track.title ?? track.language ?? track.index
            let labelAsOriginal = track.index == original?.index && !name.lowercased().contains("original")
            return MyTubeYouTubeSubtitleChoice(track: track, title: labelAsOriginal ? "\(name) (original)" : name)
        }
    }

    private static func isLanguage(_ language: String?, _ title: String, _ code: String, _ name: String) -> Bool {
        let language = (language ?? "").lowercased()
        return language == code || language.hasPrefix("\(code)-") || title.contains(name)
    }
}

@MainActor
final class MyTubeYouTubePlayerModel: ObservableObject {

    static let speedOptions: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    let videoId: String
    let player = AVPlayer()

    weak var playerController: AVPlayerViewController?

    /// Kept up to date by the player's delegate, so Menu can hide the transport bar before it leaves the player.
    var isTransportBarVisible = false

    @Published
    private(set) var speed: Float = 1.0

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
    private var lastTransportBarHide = Date.distantPast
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

    var audioChoices: [MyTubeYouTubeAudioChoice] {
        guard let playback else { return [] }
        return MyTubeYouTubeTrackFilter.audio(playback.audioTracks, selected: playback.selectedAudioIndex)
    }

    var subtitleChoices: [MyTubeYouTubeSubtitleChoice] {
        guard let playback else { return [] }
        return MyTubeYouTubeTrackFilter.subtitles(playback.subtitles, selected: selectedSubtitleIndex)
    }

    func setSpeed(_ speed: Float) {
        self.speed = speed
        menuVersion += 1

        player.defaultRate = speed
        if player.timeControlStatus != .paused {
            player.rate = speed
        }
    }

    /// Hides the system transport bar if it is showing and reports whether it did.
    /// There is no public hide API, so the controls are switched off and on again.
    func hideTransportBar() -> Bool {
        guard isTransportBarVisible, let controller = playerController else { return false }

        // A second press right after a hide leaves the player, even if the system brought the bar back.
        guard Date().timeIntervalSince(lastTransportBarHide) > 2 else { return false }
        lastTransportBarHide = Date()

        isTransportBarVisible = false
        controller.showsPlaybackControls = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak controller] in
            controller?.showsPlaybackControls = true
        }
        return true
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

        let audioChoices = self.audioChoices
        if audioChoices.count > 1 {
            let actions = audioChoices.map { choice in
                UIAction(title: choice.title, state: choice.track.index == audio ? .on : .off) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.setAudio(choice.track.index, quality: qualityParameter) }
                }
            }
            items.append(UIMenu(title: "Audio", children: actions))
        }

        let subtitleChoices = self.subtitleChoices
        if !subtitleChoices.isEmpty {
            var actions = [
                UIAction(title: "Off", state: selectedSubtitleIndex == nil ? .on : .off) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.selectSubtitle(nil) }
                }
            ]
            actions += subtitleChoices.map { choice in
                UIAction(
                    title: choice.title,
                    state: choice.track.index == selectedSubtitleIndex ? .on : .off
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in await self?.selectSubtitle(choice.track) }
                }
            }
            items.append(UIMenu(title: "Subtitles", children: actions))
        }

        let speedActions = Self.speedOptions.map { option in
            UIAction(title: Self.speedLabel(option), state: option == speed ? .on : .off) { [weak self] _ in
                Task { @MainActor [weak self] in self?.setSpeed(option) }
            }
        }
        items.append(UIMenu(title: "Speed", children: speedActions))

        return items
    }

    static func speedLabel(_ speed: Float) -> String {
        speed == 1 ? "Normal" : String(format: "%g×", speed)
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
            player.defaultRate = speed
            player.play()
            if speed != 1 {
                player.rate = speed
            }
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

/// Subtitle, audio, quality, and speed choices in the swipe-down info panel, one column each.
/// Selecting an option leaves the panel open; Menu closes it.
private struct MyTubeYouTubeTrackPanel: View {

    @ObservedObject
    var model: MyTubeYouTubePlayerModel

    var body: some View {
        ScrollView {
            if let playback = model.playback {
                let subtitleChoices = model.subtitleChoices
                let audioChoices = model.audioChoices

                HStack(alignment: .top, spacing: 40) {
                    if !subtitleChoices.isEmpty {
                        column("Subtitles") {
                            choiceButton("Off", isSelected: model.selectedSubtitleIndex == nil) {
                                model.chooseSubtitle(nil)
                            }

                            ForEach(subtitleChoices) { choice in
                                choiceButton(choice.title, isSelected: choice.track.index == model.selectedSubtitleIndex) {
                                    model.chooseSubtitle(choice.track)
                                }
                            }
                        }
                    }

                    if audioChoices.count > 1 {
                        column("Audio") {
                            ForEach(audioChoices) { choice in
                                choiceButton(choice.title, isSelected: choice.track.index == playback.selectedAudioIndex) {
                                    model.chooseAudio(choice.track.index)
                                }
                            }
                        }
                    }

                    if !playback.qualities.isEmpty {
                        column("Quality") {
                            ForEach(playback.qualities) { quality in
                                choiceButton(quality.label, isSelected: quality.isActive) {
                                    model.chooseQuality(quality.id)
                                }
                            }
                        }
                    }

                    column("Speed") {
                        ForEach(MyTubeYouTubePlayerModel.speedOptions, id: \.self) { option in
                            choiceButton(MyTubeYouTubePlayerModel.speedLabel(option), isSelected: option == model.speed) {
                                model.setSpeed(option)
                            }
                        }
                    }
                }
                .padding(.horizontal, 60)
                .padding(.vertical, 40)
            }
        }
        // A dark backdrop keeps the options readable over bright video.
        .background(Color.black.opacity(0.7).ignoresSafeArea())
    }

    private func column<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .focusSection()
    }

    private func choiceButton(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .lineLimit(1)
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

    @MainActor
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {

        var menuVersion = -1
        let model: MyTubeYouTubePlayerModel

        init(model: MyTubeYouTubePlayerModel) {
            self.model = model
        }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willTransitionToVisibilityOfTransportBar visible: Bool,
            with coordinator: any AVPlayerViewControllerAnimationCoordinator
        ) {
            model.isTransportBarVisible = visible
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = model.player
        controller.delegate = context.coordinator
        model.playerController = controller

        let panel = UIHostingController(rootView: MyTubeYouTubeTrackPanel(model: model))
        panel.title = "Options"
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
            // Menu hides the progress bar first; pressing it again leaves the player.
            if !model.hideTransportBar() {
                dismiss()
            }
        }
        .task {
            await model.load()
        }
        .onDisappear {
            model.stop()
        }
    }
}
