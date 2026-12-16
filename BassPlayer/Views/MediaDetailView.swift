import SwiftUI

/// Plex-style detail page for a movie or episode: backdrop, poster/still, ratings, synopsis,
/// Play / Resume / Play from start / Mark watched actions, technical specs, cast, and (for
/// episodes) the rest of the season.
struct MediaDetailView: View {
    let item: MediaItem
    @EnvironmentObject private var library: LibraryStore
    @State private var details: MediaDetails?
    @State private var loadingDetails = false
    @State private var isWatched = false
    @State private var togglingWatched = false
    @State private var removingContinue = false
    @State private var seasonEpisodes: [MediaItem] = []
    @State private var selectedVersionID: String? = nil
    @State private var selectedActor: MediaDetails.CastMember? = nil

    private var activeItem: MediaItem { details?.item ?? item }

    private var versions: [MediaVersion] { details?.versions ?? [] }

    private var selectedVersion: MediaVersion? {
        versions.first { $0.id == selectedVersionID } ?? versions.first
    }

    private var selectedVersionItem: MediaItem {
        if let v = selectedVersion {
            return activeItem.applying(version: v)
        }
        return activeItem
    }

    private var resumeSeconds: Double? {
        guard let pos = library.savedPosition(for: activeItem), pos >= 15 else { return nil }
        if let mins = activeItem.runtimeMinutes, mins > 0, pos >= Double(mins) * 60 * LibraryStore.watchedThreshold {
            return nil
        }
        return pos
    }

    private var resolutionLabel: String? {
        guard let w = selectedVersionItem.width, let h = selectedVersionItem.height, w > 0, h > 0 else { return nil }
        if w >= 3500 || h >= 2000 { return "4K" }
        if w >= 1800 || h >= 1000 { return "1080p" }
        if w >= 1200 || h >= 700 { return "720p" }
        return "\(h)p"
    }

    private var parentShow: MediaItem? {
        guard let key = activeItem.parentShowKey else { return nil }
        return library.items(for: activeItem.source).first { $0.showKey == key }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                hero
                if let overview = activeItem.overview, !overview.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Overview").font(.title3.weight(.semibold))
                        Text(overview)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if hasSpecs {
                    specsSection
                }
                if let cast = details?.cast, !cast.isEmpty {
                    castSection(cast)
                }
                if activeItem.isEpisode, !seasonEpisodes.isEmpty {
                    seasonSection
                }
            }
            .padding(Metrics.pagePadding)
        }
        .navigationTitle(activeItem.title)
        #if !os(tvOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: item.id) {
            await loadDetails()
        }
        .sheet(item: $selectedActor) { actor in
            ActorFilmographySheet(actor: actor, source: activeItem.source)
        }
    }

    // MARK: - Hero

    private var hero: some View {
        ZStack(alignment: .bottomLeading) {
            if let backdrop = details?.backdropURL ?? activeItem.artURL {
                AsyncImage(url: backdrop) { phase in
                    if case .success(let image) = phase {
                        image
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity, minHeight: 280, maxHeight: 380)
                            .clipped()
                            .overlay {
                                LinearGradient(
                                    colors: [.black.opacity(0.15), .black.opacity(0.65), .black.opacity(0.92)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 28) {
                artworkThumb
                VStack(alignment: .leading, spacing: 10) {
                    if activeItem.isEpisode {
                        episodeEyebrow
                    }
                    Text(activeItem.title)
                        .font(.largeTitle.weight(.bold))
                        .lineLimit(3)
                    if let tagline = details?.tagline, !tagline.isEmpty {
                        Text(tagline)
                            .font(.callout.italic())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    metadataRow
                    if !selectedVersionItem.formatBadge.isEmpty || resolutionLabel != nil {
                        techBadgeRow
                    }
                    if versions.count > 1 {
                        versionPicker
                    }
                    actionButtons
                        .padding(.top, 6)
                }
                Spacer(minLength: 0)
            }
            .padding(24)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder
    private var artworkThumb: some View {
        if activeItem.isEpisode {
            Artwork(url: activeItem.artURL ?? activeItem.posterURL, title: activeItem.title, aspect: 16 / 9)
                .frame(width: Metrics.videoMin)
                .overlay(alignment: .bottom) {
                    if let progress = library.displayProgress(for: activeItem) {
                        ProgressView(value: progress).tint(.white).padding(.horizontal, 12).padding(.bottom, 10)
                    }
                }
        } else {
            Artwork(url: activeItem.posterURL, title: activeItem.title, aspect: 2 / 3)
                .frame(width: Metrics.posterMax)
                .overlay(alignment: .bottom) {
                    if let progress = library.displayProgress(for: activeItem) {
                        ProgressView(value: progress).tint(.white).padding(.horizontal, 12).padding(.bottom, 10)
                    }
                }
        }
    }

    private var episodeEyebrow: some View {
        HStack(spacing: 10) {
            if let show = parentShow {
                NavigationLink(value: show) {
                    Label(show.title, systemImage: "tv")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                #if !os(tvOS)
                .controlSize(.small)
                #endif
            } else if let showTitle = activeItem.showTitle, !showTitle.isEmpty {
                Text(showTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if activeItem.season != nil || activeItem.episodeNumber != nil {
                Text(activeItem.episodeCode)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var metadataRow: some View {
        HStack(spacing: 10) {
            if let date = details?.airedDate, !date.isEmpty {
                Text(activeItem.isEpisode ? date : String(date.prefix(4)))
            } else if let year = details?.year {
                Text(String(year))
            } else if !activeItem.isEpisode, let sub = activeItem.subtitle, !sub.isEmpty {
                Text(sub)
            }
            if let cr = details?.contentRating, !cr.isEmpty {
                Text(cr)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary, lineWidth: 1))
            }
            if let rating = details?.rating, rating > 0 {
                Label(String(format: "%.1f", rating), systemImage: "star.fill")
                    .foregroundStyle(.yellow)
            }
            if let rt = activeItem.runtimeText {
                Text(rt)
            }
            if isWatched {
                Label("Watched", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if loadingDetails {
                ProgressView()
                    #if !os(tvOS)
                    .controlSize(.small)
                    #endif
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    private var techBadgeRow: some View {
        HStack(spacing: 8) {
            if let res = resolutionLabel { badge(res) }
            if let r = selectedVersionItem.videoRange, r.uppercased() != "SDR" { badge(r) }
            if let vc = selectedVersionItem.videoCodec { badge(vc.uppercased()) }
            if let ac = selectedVersionItem.audioCodec {
                let ch = selectedVersionItem.audioChannels.map { $0 == 6 ? " 5.1" : $0 == 8 ? " 7.1" : $0 == 2 ? " 2.0" : " \($0)ch" } ?? ""
                badge("\(ac.uppercased())\(ch)")
            }
            if let st = selectedVersionItem.stereo {
                badge(st.label.replacingOccurrences(of: "3D · ", with: "3D "))
            }
            if details?.markers.contains(where: { $0.kind == .intro }) == true {
                badge("Intro Skip")
            }
        }
    }

    private var versionPicker: some View {
        Menu {
            ForEach(versions) { v in
                Button {
                    selectedVersionID = v.id
                } label: {
                    if v.id == selectedVersion?.id {
                        Label(v.label, systemImage: "checkmark")
                    } else {
                        Text(v.label)
                    }
                }
            }
        } label: {
            Label("Version: \(selectedVersion?.label ?? "")", systemImage: "film.stack")
                .font(.subheadline.weight(.medium))
        }
        .buttonStyle(.bordered)
        #if !os(tvOS)
        .controlSize(.small)
        #endif
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var actionButtons: some View {
        HStack(spacing: 12) {
            Button {
                library.play(selectedVersionItem)
            } label: {
                if let sec = resumeSeconds {
                    Label("Resume (\(Self.formatTime(sec)))", systemImage: "play.fill")
                } else {
                    Label("Play", systemImage: "play.fill")
                }
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("detailPlayButton")

            #if os(visionOS)
            Button {
                library.play(selectedVersionItem, openInCinema: true)
            } label: {
                Label("Cinema", systemImage: "rectangle.inset.filled.on.rectangle")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("detailCinemaButton")
            #endif

            if resumeSeconds != nil {
                Button {
                    library.play(selectedVersionItem, fromStart: true)
                } label: {
                    Label("Play from start", systemImage: "gobackward")
                }
                .buttonStyle(.bordered)
            }

            if activeItem.source == .plex || activeItem.source == .jellyfin {
                Button {
                    Task { await toggleWatched() }
                } label: {
                    Label(isWatched ? "Mark unwatched" : "Mark watched",
                          systemImage: isWatched ? "eye.slash" : "checkmark.circle")
                }
                .buttonStyle(.bordered)
                .disabled(togglingWatched)
            }

            if resumeSeconds != nil || library.isInContinueWatching(activeItem) {
                Button(role: .destructive) {
                    Task { await removeFromContinueWatching() }
                } label: {
                    Label("Remove from Continue Watching", systemImage: "xmark.circle")
                }
                .buttonStyle(.bordered)
                .disabled(removingContinue)
            }
        }
    }

    // MARK: - Specs, Cast, Season Episodes

    private var hasSpecs: Bool {
        guard let d = details else { return false }
        return !d.genres.isEmpty || !d.directors.isEmpty || !d.writers.isEmpty
            || (d.studio?.isEmpty == false) || !d.audioTracks.isEmpty || !d.subtitleTracks.isEmpty
    }

    @ViewBuilder
    private var specsSection: some View {
        if let d = details {
            VStack(alignment: .leading, spacing: 10) {
                Text("Details").font(.title3.weight(.semibold))
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
                    if !d.genres.isEmpty { specRow("Genres", d.genres.joined(separator: ", ")) }
                    if !d.directors.isEmpty { specRow("Directed by", d.directors.joined(separator: ", ")) }
                    if !d.writers.isEmpty { specRow("Written by", d.writers.joined(separator: ", ")) }
                    if let studio = d.studio, !studio.isEmpty { specRow("Studio", studio) }
                    if !d.audioTracks.isEmpty { specRow("Audio", d.audioTracks.prefix(4).joined(separator: " · ")) }
                    if !d.subtitleTracks.isEmpty { specRow("Subtitles", d.subtitleTracks.prefix(6).joined(separator: " · ")) }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private func specRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline)
        }
    }

    private func castSection(_ cast: [MediaDetails.CastMember]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Cast")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 18) {
                    ForEach(cast) { person in
                        Button {
                            selectedActor = person
                        } label: {
                            VStack(spacing: 6) {
                                CastAvatar(url: person.thumbURL, name: person.name)
                                Text(person.name)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                if let role = person.role, !role.isEmpty {
                                    Text(role)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .frame(width: 110)
                        }
                        .cardButtonStyle()
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollClipDisabled()
        }
    }

    private var seasonSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(
                title: activeItem.season.map { $0 == 0 ? "Specials" : "Season \($0)" } ?? "Episodes",
                detail: "\(seasonEpisodes.count)"
            )
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: Metrics.spacing) {
                    ForEach(seasonEpisodes) { ep in
                        if ep.id == activeItem.id {
                            EpisodeCard(item: ep, progress: library.displayProgress(for: ep))
                                .frame(width: Metrics.videoMin)
                                .overlay(alignment: .topTrailing) {
                                    Text("Current")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 7).padding(.vertical, 3)
                                        .background(.tint, in: Capsule())
                                        .foregroundStyle(.white)
                                        .padding(8)
                                }
                        } else {
                            NavigationLink(value: ep) {
                                EpisodeCard(item: ep, progress: library.displayProgress(for: ep))
                                    .frame(width: Metrics.videoMin)
                            }
                            .cardButtonStyle()
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollClipDisabled()
        }
    }

    // MARK: - Data loading

    private func loadDetails() async {
        loadingDetails = true
        selectedVersionID = nil
        defer { loadingDetails = false }
        async let fetchedDetails = library.details(for: item)
        async let fetchedEpisodes: [MediaItem] = {
            guard item.isEpisode, let key = item.parentShowKey, item.source == .plex || item.source == .jellyfin else { return [] }
            return (try? await library.episodes(showKey: key, source: item.source)) ?? []
        }()
        if let d = await fetchedDetails {
            details = d
            isWatched = d.isWatched
        }
        let allEps = await fetchedEpisodes
        if !allEps.isEmpty {
            if let s = item.season {
                seasonEpisodes = allEps.filter { $0.season == s }
            } else {
                seasonEpisodes = allEps
            }
        }
    }

    private func toggleWatched() async {
        togglingWatched = true
        defer { togglingWatched = false }
        let target = !isWatched
        let ok = await library.markWatched(activeItem, watched: target)
        if ok {
            isWatched = target
            if target {
                details?.item.serverResumeSeconds = nil
            }
        }
    }

    private func removeFromContinueWatching() async {
        removingContinue = true
        defer { removingContinue = false }
        await library.removeFromContinueWatching(activeItem)
        details?.item.serverResumeSeconds = nil
    }

    private static func formatTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

private struct CastAvatar: View {
    let url: URL?
    let name: String

    var body: some View {
        ZStack {
            Circle().fill(.quaternary)
            Text(initials)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.secondary)
            if let url {
                AsyncImage(url: url) { phase in
                    if case .success(let img) = phase {
                        img.resizable().scaledToFill()
                    }
                }
            }
        }
        .frame(width: 84, height: 84)
        .clipShape(Circle())
    }

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }
}

/// Movies and series in the user's Plex / Jellyfin library featuring a tapped cast member.
private struct ActorFilmographySheet: View {
    let actor: MediaDetails.CastMember
    let source: MediaSource
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var items: [MediaItem] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView("Searching \(source.label)…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if items.isEmpty {
                    ContentUnavailableView {
                        Label("No other titles found", systemImage: "person.fill")
                    } description: {
                        Text("No movies or series featuring \(actor.name) were found in \(source.label).")
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: Metrics.posterColumns, alignment: .leading, spacing: Metrics.spacing) {
                            ForEach(items) { film in
                                OpenItemButton(item: film) {
                                    PosterCard(item: film, progress: library.displayProgress(for: film))
                                }
                                .contextMenu {
                                    if !film.isShow {
                                        Button {
                                            dismiss()
                                            library.play(film)
                                        } label: {
                                            Label("Play now", systemImage: "play.fill")
                                        }
                                    }
                                }
                            }
                        }
                        .padding(Metrics.pagePadding)
                    }
                }
            }
            .navigationTitle(actor.name)
            .navigationDestination(for: MediaItem.self) { film in
                if film.isShow {
                    ShowEpisodesView(show: film)
                } else {
                    MediaDetailView(item: film)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: actor.id) {
                loading = true
                items = await library.items(featuringActor: actor.name, source: source)
                loading = false
            }
        }
    }
}
