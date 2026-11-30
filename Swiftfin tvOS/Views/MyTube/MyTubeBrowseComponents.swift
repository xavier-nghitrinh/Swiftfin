//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// swiftlint:disable hard_coded_display_string

import FactoryKit
import JellyfinAPI
import SwiftUI

// MARK: - Search

/// A button that opens a text prompt, so search is opt-in rather than a permanent bar on the screen.
/// The query is committed when the prompt is submitted; once set, it also shows on the button and can be cleared.
struct MyTubeSearchButton: View {

    @Binding
    var text: String

    let prompt: String

    @State
    private var isPresenting = false

    var body: some View {
        HStack(spacing: 12) {
            Button {
                isPresenting = true
            } label: {
                Label(text.isEmpty ? "Search" : text, systemImage: "magnifyingglass")
                    .font(.callout)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Label("Clear", systemImage: "xmark.circle.fill")
                        .font(.callout)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
            }
        }
        .fullScreenCover(isPresented: $isPresenting) {
            MyTubeSearchPrompt(text: $text, prompt: prompt)
        }
    }
}

private struct MyTubeSearchPrompt: View {

    @Binding
    var text: String

    let prompt: String

    @Environment(\.dismiss)
    private var dismiss

    @State
    private var draft: String

    init(text: Binding<String>, prompt: String) {
        self._text = text
        self.prompt = prompt
        self._draft = State(initialValue: text.wrappedValue)
    }

    private func submit() {
        text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        dismiss()
    }

    var body: some View {
        VStack(spacing: 48) {
            Text(prompt)
                .font(.title2)
                .fontWeight(.bold)

            TextField(prompt, text: $draft)
                .submitLabel(.search)
                .onSubmit { submit() }
                .frame(maxWidth: 1000)

            HStack(spacing: 32) {
                Button("Search", action: submit)

                Button("Cancel", role: .cancel) {
                    dismiss()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Formatting

enum MyTubeFormat {

    /// "1h 42m" or "45m", or nil when the duration is unknown.
    static func duration(_ seconds: Double) -> String? {
        guard seconds > 0 else { return nil }

        let totalMinutes = Int((seconds / 60).rounded())
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60

        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(max(minutes, 1))m"
    }
}

// MARK: - Featured hero

/// Full-width banner for the random featured movie or show at the top of a browse screen.
struct MyTubeFeaturedHero<Actions: View>: View {

    let badge: String
    let badgeTint: Color
    let title: String
    let placeholderSystemName: String
    let backdropPath: String?
    let rating: Double?
    let metadata: [String]
    let genres: [String]
    let overview: String?
    private let actions: Actions

    init(
        badge: String,
        badgeTint: Color,
        title: String,
        placeholderSystemName: String,
        backdropPath: String?,
        rating: Double?,
        metadata: [String],
        genres: [String],
        overview: String?,
        @ViewBuilder actions: () -> Actions
    ) {
        self.badge = badge
        self.badgeTint = badgeTint
        self.title = title
        self.placeholderSystemName = placeholderSystemName
        self.backdropPath = backdropPath
        self.rating = rating
        self.metadata = metadata
        self.genres = genres
        self.overview = overview
        self.actions = actions()
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            MyTubeArtworkView(imagePath: backdropPath, placeholderSystemName: placeholderSystemName)

            LinearGradient(
                colors: [.black.opacity(0.0), .black.opacity(0.55), .black.opacity(0.9)],
                startPoint: .top,
                endPoint: .bottom
            )

            LinearGradient(
                colors: [.black.opacity(0.7), .black.opacity(0.0)],
                startPoint: .leading,
                endPoint: .trailing
            )

            VStack(alignment: .leading, spacing: 16) {
                Text(badge.uppercased())
                    .font(.caption)
                    .fontWeight(.bold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(badgeTint, in: RoundedRectangle(cornerRadius: 6))

                Text(title)
                    .font(.largeTitle.bold())
                    .lineLimit(2)

                HStack(spacing: 14) {
                    if let rating {
                        Label {
                            Text(rating, format: .number.precision(.fractionLength(1)))
                        } icon: {
                            Image(systemName: "star.fill")
                                .foregroundStyle(.yellow)
                        }
                    }

                    ForEach(Array(metadata.enumerated()), id: \.offset) { _, value in
                        Text(value)
                    }

                    ForEach(genres, id: \.self) { genre in
                        Text(genre)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.white.opacity(0.16), in: Capsule())
                    }
                }
                .font(.callout)
                .foregroundStyle(.white.opacity(0.92))

                if let overview, !overview.isEmpty {
                    Text(overview)
                        .font(.callout)
                        .lineSpacing(4)
                        .lineLimit(3)
                        .foregroundStyle(.white.opacity(0.85))
                }

                HStack(spacing: 16) {
                    actions
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: 1000, alignment: .leading)
            .padding(.horizontal, 50)
            .padding(.vertical, 40)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 560)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 50)
    }
}

// MARK: - Poster cards

enum MyTubePosterMetrics {

    static let width: CGFloat = 230
    static let aspectRatio: CGFloat = 2.0 / 3.0
    static let spacing: CGFloat = 30
    static let columnCount = 7

    static var gridColumns: [GridItem] {
        Array(repeating: GridItem(.fixed(width), spacing: spacing), count: columnCount)
    }
}

/// Portrait poster with rating, watched, and progress overlays, as on the web app.
struct MyTubePosterCard: View {

    let imagePath: String?
    let placeholderSystemName: String
    let title: String
    var subtitle: String?
    var rating: Double?
    var watched = false
    var progress: Double = 0
    let action: () -> Void

    var body: some View {
        MyTubeTileButton(action: action) { isFocused in
            VStack(alignment: .leading, spacing: 10) {
                MyTubeArtworkView(imagePath: imagePath, placeholderSystemName: placeholderSystemName)
                    .aspectRatio(MyTubePosterMetrics.aspectRatio, contentMode: .fit)
                    .overlay(alignment: .topTrailing) {
                        if let rating, rating > 0 {
                            HStack(spacing: 4) {
                                Image(systemName: "star.fill")
                                Text(rating, format: .number.precision(.fractionLength(1)))
                            }
                            .font(.caption2.bold())
                            .foregroundStyle(.yellow)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                            .padding(8)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if watched {
                            Text("WATCHED")
                                .font(.caption2.bold())
                                .foregroundStyle(.green)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
                                .padding(8)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !watched, progress > 0 {
                            GeometryReader { geometry in
                                ZStack(alignment: .leading) {
                                    Color.white.opacity(0.3)
                                    Color.red
                                        .frame(width: geometry.size.width * min(progress, 1))
                                }
                            }
                            .frame(height: 6)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(isFocused ? Color.white : .clear, lineWidth: MyTubeTileMetrics.focusBorderWidth)
                            .allowsHitTesting(false)
                    }

                Text(title)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                    .frame(height: 56, alignment: .topLeading)

                Text(subtitle ?? " ")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: MyTubePosterMetrics.width, alignment: .leading)
            .scaleEffect(isFocused ? 1.05 : 1.0)
            .animation(.easeOut(duration: 0.15), value: isFocused)
        }
    }
}

/// A titled horizontal row of cards.
struct MyTubeShelf<Content: View>: View {

    let title: String
    private let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3)
                .fontWeight(.bold)
                .padding(.horizontal, 50)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: MyTubePosterMetrics.spacing) {
                    content
                }
                .padding(.horizontal, 50)
                .padding(.vertical, 24)
            }
            .focusEffectDisabled()
        }
    }
}

/// A titled grid of poster cards, used for the full catalog and for search results.
struct MyTubePosterGrid<Content: View>: View {

    let title: String
    private let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title)
                .font(.title3)
                .fontWeight(.bold)
                .padding(.horizontal, 50)

            LazyVGrid(columns: MyTubePosterMetrics.gridColumns, alignment: .leading, spacing: 30) {
                content
            }
            .padding(.horizontal, 50)
            .focusEffectDisabled()
        }
    }
}

// MARK: - Movie playback

/// Starts a movie through the Jellyfin player, resuming from the saved position.
struct MyTubeMoviePlayButton: View {

    @Injected(\.currentUserSession)
    private var userSession

    @PlayMedia
    private var playMedia

    let movie: MyTubeMovie

    @State
    private var isLoading = false

    @State
    private var errorMessage: String?

    private var title: String {
        if isLoading { return "Loading..." }
        return movie.playbackPosition > 15 && !movie.watched ? "Resume" : "Play"
    }

    private func play() {
        guard !isLoading else { return }
        guard let userSession else {
            errorMessage = MyTubeError.noActiveServer.localizedDescription
            return
        }
        isLoading = true

        Task { @MainActor in
            defer { isLoading = false }
            do {
                let video = movie.asVideoItem
                let entry = try await userSession.getFullItem(id: video.jellyfinItemId)
                var configuration = MediaPlaybackConfiguration()
                if video.playbackPosition > 0, !video.watched {
                    configuration.startSeconds = .seconds(video.playbackPosition)
                }

                let snapshot = entry.snapshot
                let fallbackDuration = Double(snapshot.runTimeTicks ?? 0) / 10_000_000.0
                let duration = video.duration > 0 ? video.duration : fallbackDuration
                MyTubePlaybackTracker.shared.startTracking(videoId: video.videoId, duration: duration)
                playMedia(intent: PlaybackIntent(item: snapshot, configuration: configuration))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    var body: some View {
        Button(action: play) {
            Label(title, systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .disabled(isLoading)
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
