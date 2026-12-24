import Foundation
import SwiftUI
import Combine

/// Player backend choice. FFmpeg (KSPlayer) direct-plays everything; AVPlayer is the fallback.
enum PlayerBackend: String, CaseIterable, Identifiable {
    case ffmpeg, avplayer
    var id: String { rawValue }
    var label: String { self == .ffmpeg ? "FFmpeg (all formats)" : "AVPlayer (MP4 only)" }
}

/// Top-level destinations of the app (tab bar / sidebar).
enum AppTab: String, CaseIterable, Identifiable {
    case home, jellyfin, plex, nuvio, youtube, nas, playstation, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .jellyfin: return "Jellyfin"
        case .plex: return "Plex"
        case .nuvio: return "Nuvio"
        case .youtube: return "YouTube"
        case .nas: return "NAS"
        case .playstation: return "PlayStation"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "house.fill"
        case .jellyfin: return "film.stack"
        case .plex: return "play.rectangle.on.rectangle.fill"
        case .nuvio: return "popcorn.fill"
        case .youtube: return "play.tv.fill"
        case .nas: return "externaldrive.connected.to.line.below.fill"
        case .playstation: return "gamecontroller.fill"
        case .settings: return "gearshape.fill"
        }
    }

    var source: MediaSource? {
        switch self {
        case .jellyfin: return .jellyfin
        case .plex: return .plex
        case .nuvio: return .nuvio
        case .youtube: return .youtube
        case .nas: return .nas
        default: return nil
        }
    }

    init(source: MediaSource) {
        switch source {
        case .jellyfin: self = .jellyfin
        case .plex: self = .plex
        case .youtube: self = .youtube
        case .nas: self = .nas
        case .nuvio: self = .nuvio
        }
    }
}

/// Top-level alias so both `SubtitlePreferenceMode` and `LibraryStore.SubtitlePreferenceMode` work.
typealias SubtitlePreferenceMode = LibraryStore.SubtitlePreferenceMode

/// App-wide settings and the merged library from Jellyfin + Plex.
@MainActor
final class LibraryStore: ObservableObject {
    enum SubtitlePreferenceMode: String, CaseIterable, Identifiable, Sendable {
        case off, forced, always
        var id: String { rawValue }
        var label: String {
            switch self {
            case .off: return "Off"
            case .forced: return "Forced only"
            case .always: return "Always on"
            }
        }
    }

    let jellyfin: JellyfinClient
    let plex: PlexClient
    let youtube: YouTubeClient
    let nas: NASClient
    let nuvio: NuvioClient
    /// The one running playback (player + bass pipeline), shared by the player window and the
    /// cinema screen so the window can close while the film keeps playing.
    let playback = PlaybackController()
    private let defaults = UserDefaults.standard
    private var cancellables = Set<AnyCancellable>()

    @Published var selectedSource: MediaSource { didSet { defaults.set(selectedSource.rawValue, forKey: "lib.source") } }
    @Published var selectedTab: AppTab { didSet { defaults.set(selectedTab.rawValue, forKey: "lib.tab") } }
    @Published var backend: PlayerBackend { didSet { defaults.set(backend.rawValue, forKey: "lib.backend") } }
    @Published var searchText = ""
    /// The item being played (tvOS presents it full screen; visionOS opens the player window).
    @Published var nowPlaying: MediaItem?
    /// Bumped on every `play(_:)` so the same item can be played again.
    @Published private(set) var playCounter = 0
    /// Bumped by `play(_:)` when the item is already in a player window but has to start again:
    /// opening that window again only brings it to the front.
    @Published private(set) var restartCounter = 0
    @Published var showEpisodes: Bool { didSet { defaults.set(showEpisodes, forKey: "lib.showEpisodes") } }
    @Published var autoplayNext: Bool { didSet { defaults.set(autoplayNext, forKey: "lib.autoplayNext") } }
    @Published var resumePlayback: Bool { didSet { defaults.set(resumePlayback, forKey: "lib.resume") } }
    @Published var autoOpenCinema: Bool { didSet { defaults.set(autoOpenCinema, forKey: "player.autoOpenCinema") } }
    /// Set by `play(_:fromStart:openInCinema:)` so the player window opens straight into Cinema.
    var pendingOpenCinema: Bool = false
    @Published var preferredAudioLanguage: String { didSet { defaults.set(preferredAudioLanguage, forKey: "player.prefAudioLang") } }
    @Published var preferredSubtitleLanguage: String { didSet { defaults.set(preferredSubtitleLanguage, forKey: "player.prefSubLang") } }
    @Published var subtitleMode: SubtitlePreferenceMode { didSet { defaults.set(subtitleMode.rawValue, forKey: "player.subMode") } }
    /// Ordered video files in the currently opened NAS folder, for autoplay-next.
    private var nasFolderQueue: [MediaItem] = []
    /// When set, playback pauses at this time (sleep timer).
    @Published var sleepTimerEnd: Date?
    @Published private(set) var recents: [MediaItem] = []

    init(jellyfin: JellyfinClient, plex: PlexClient, youtube: YouTubeClient, nas: NASClient, nuvio: NuvioClient) {
        self.jellyfin = jellyfin
        self.plex = plex
        self.youtube = youtube
        self.nas = nas
        self.nuvio = nuvio
        selectedSource = MediaSource(rawValue: defaults.string(forKey: "lib.source") ?? "") ?? .jellyfin
        selectedTab = AppTab(rawValue: defaults.string(forKey: "lib.tab") ?? "") ?? .home
        backend = PlayerBackend(rawValue: defaults.string(forKey: "lib.backend") ?? "") ?? .ffmpeg
        showEpisodes = defaults.object(forKey: "lib.showEpisodes") as? Bool ?? false
        autoplayNext = defaults.object(forKey: "lib.autoplayNext") as? Bool ?? true
        resumePlayback = defaults.object(forKey: "lib.resume") as? Bool ?? true
        autoOpenCinema = defaults.object(forKey: "player.autoOpenCinema") as? Bool ?? false
        preferredAudioLanguage = defaults.string(forKey: "player.prefAudioLang") ?? "en"
        preferredSubtitleLanguage = defaults.string(forKey: "player.prefSubLang") ?? "en"
        subtitleMode = SubtitlePreferenceMode(rawValue: defaults.string(forKey: "player.subMode") ?? "") ?? .off
        if let data = defaults.data(forKey: "lib.recents"), let r = try? JSONDecoder().decode([MediaItem].self, from: data) { recents = r }
        // Re-publish when either client changes so views depending on `items` refresh.
        jellyfin.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        plex.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        youtube.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        nas.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        nuvio.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
    }

    // MARK: - Per-source state

    func isSignedIn(_ source: MediaSource) -> Bool {
        switch source {
        case .jellyfin: return jellyfin.isSignedIn
        case .plex: return plex.isSignedIn && plex.hasServer
        case .youtube: return true
        case .nas: return true
        case .nuvio: return true
        }
    }

    func isBusy(_ source: MediaSource) -> Bool {
        switch source {
        case .jellyfin: return jellyfin.isBusy
        case .plex: return plex.isBusy
        case .youtube: return youtube.isBusy
        case .nas: return false
        case .nuvio: return nuvio.isBusy
        }
    }

    func error(for source: MediaSource) -> String? {
        switch source {
        case .jellyfin: return jellyfin.errorMessage
        case .plex: return plex.errorMessage
        case .youtube: return youtube.errorMessage
        case .nas: return nas.errorMessage
        case .nuvio: return nuvio.errorMessage
        }
    }

    /// Everything a source currently offers, unfiltered (YouTube: the current search result).
    func items(for source: MediaSource) -> [MediaItem] {
        switch source {
        case .jellyfin: return jellyfin.items
        case .plex: return plex.items
        case .youtube: return youtube.items
        case .nas: return []          // NAS has its own folder browser
        case .nuvio: return []        // Nuvio has its own catalogue screens
        }
    }

    /// In a task of its own. SwiftUI cancels a view's `.task` or `.refreshable` when the tab or the
    /// list changes under it, and a library cut off after its first page looks complete.
    func refresh(_ source: MediaSource) async {
        await Task { await loadNow(source) }.value
    }

    private func loadNow(_ source: MediaSource) async {
        switch source {
        case .jellyfin: await jellyfin.loadLibrary()
        case .plex: await plex.loadLibrary()
        case .youtube: await youtube.loadLibrary()
        case .nas: break
        case .nuvio: await nuvio.loadRows()
        }
    }

    /// One-line connection summary for the Home and Settings screens.
    func status(of source: MediaSource) -> String {
        switch source {
        case .jellyfin:
            return jellyfin.isSignedIn ? "\(jellyfin.items.count) titles · \(jellyfin.serverURL)" : "Not signed in"
        case .plex:
            if !plex.isSignedIn { return "Not signed in" }
            return plex.hasServer ? "\(plex.items.count) titles · \(plex.serverName)" : "Signed in · no server chosen"
        case .youtube:
            return youtube.account.isSignedIn ? "Signed in" : "No account needed"
        case .nas:
            return nas.shares.isEmpty ? "No shares added" : "\(nas.shares.count) share\(nas.shares.count == 1 ? "" : "s")"
        case .nuvio:
            let n = nuvio.addons.count
            return "\(n) addon\(n == 1 ? "" : "s")" + (nuvio.hasStreamAddon ? "" : " · add a stream addon")
        }
    }

    // MARK: - Home rows (Plex / Jellyfin)

    func shelves(for source: MediaSource) -> [Shelf] {
        switch source {
        case .jellyfin: return jellyfin.shelves
        case .plex: return plex.shelves
        default: return []
        }
    }

    func isLoadingShelves(_ source: MediaSource) -> Bool {
        switch source {
        case .jellyfin: return jellyfin.isLoadingShelves
        case .plex: return plex.isLoadingShelves
        default: return false
        }
    }

    private var shelvesLoadedAt: [MediaSource: Date] = [:]

    /// Reload a server's Home rows; `ifOlderThan` skips the reload when they are fresh enough.
    func refreshShelves(_ source: MediaSource, ifOlderThan age: TimeInterval = 0) async {
        if age > 0, !shelves(for: source).isEmpty, let t = shelvesLoadedAt[source], Date().timeIntervalSince(t) < age { return }
        await Task {      // not the view's task, see `refresh`
            switch source {
            case .jellyfin: await jellyfin.loadShelves()
            case .plex: await plex.loadShelves()
            default: break
            }
        }.value
        if !shelves(for: source).isEmpty {
            shelvesLoadedAt[source] = Date()
        }
    }

    /// A whole row for its "See all" page.
    func shelfItems(_ link: ShelfLink, limit: Int = 300) async throws -> [MediaItem] {
        switch link.source {
        case .jellyfin: return try await jellyfin.shelfItems(link.kind, limit: limit)
        case .plex: return try await plex.shelfItems(link.kind, limit: limit)
        default: return []
        }
    }

    /// Progress for a card: this device's saved position, else the server's resume point
    /// (items in a server row were just fetched, so the server's value is current).
    func displayProgress(for item: MediaItem) -> Double? {
        if let p = progress(for: item) { return p }
        guard let s = item.serverResumeSeconds, let m = item.runtimeMinutes, m > 0 else { return nil }
        return min(1, s / (Double(m) * 60))
    }

    // Convenience for the current `selectedSource` (older call sites).
    var currentIsSignedIn: Bool { isSignedIn(selectedSource) }
    var currentIsBusy: Bool { isBusy(selectedSource) }
    var currentError: String? { error(for: selectedSource) }

    var items: [MediaItem] {
        let all = items(for: selectedSource)
        guard selectedSource == .jellyfin || selectedSource == .plex else { return all }
        return all.filter { item in
            (showEpisodes || !item.isEpisode) &&
            (searchText.isEmpty || item.title.localizedCaseInsensitiveContains(searchText) || (item.subtitle?.localizedCaseInsensitiveContains(searchText) ?? false))
        }
    }

    func refresh() async { await refresh(selectedSource) }

    // MARK: - Playback

    /// Fraction of runtime considered watched (matches Plex/Jellyfin's 90% end-credits threshold).
    static let watchedThreshold: Double = 0.90

    /// Start playing an item. tvOS presents it full screen; visionOS opens the player window
    /// (RootView watches `playCounter`). Pass `fromStart: true` to ignore resume positions, or
    /// `openInCinema: true` (visionOS) to launch directly into the immersive Cinema screen.
    func play(_ item: MediaItem, fromStart: Bool = false, openInCinema: Bool = false) {
        var toPlay = item
        if fromStart {
            clearPosition(for: item)
            defaults.removeObject(forKey: "watched.\(item.id)")
            toPlay.serverResumeSeconds = nil
        }
        // Make autoplay-next work for an episode started from Continue Watching too.
        if let key = toPlay.parentShowKey, toPlay.source == .plex || toPlay.source == .jellyfin {
            Task { _ = try? await episodes(showKey: key, source: toPlay.source) }
        }
        let restart = needsRestart(toPlay, fromStart: fromStart)
        if restart, playback.item?.id == toPlay.id {
            playback.end()
            // Ending saves the position it had reached; "from start" means not this time.
            if fromStart { clearPosition(for: item) }
        }
        pendingOpenCinema = openInCinema
        nowPlaying = toPlay
        if restart { restartCounter += 1 }
        playCounter += 1
    }

    /// Playing what is already playing just brings it to the front, unless it was asked for from
    /// the start, in another version or stream, or the running one has ended or failed.
    private func needsRestart(_ item: MediaItem, fromStart: Bool) -> Bool {
        func otherStream(than old: MediaItem) -> Bool {
            guard item.source != .youtube, item.source != .nas else { return false }   // one file each
            if let new = item.nuvioStream?.infoHash, let was = old.nuvioStream?.infoHash {
                return new != was || item.nuvioStream?.fileIdx != old.nuvioStream?.fileIdx   // links to it change
            }
            if let new = item.directURL { return Self.stripCredentials(from: new) != Self.stripCredentials(from: old.directURL) }
            return item.nuvioStream?.infoHash != old.nuvioStream?.infoHash
        }
        if let active = playback.item {
            guard active.id == item.id else { return false }
            return fromStart || playback.state == .error || playback.state == .playedToTheEnd || otherStream(than: active)
        }
        guard let last = nowPlaying, last.id == item.id else { return false }
        // AVPlayer films are not known to `playback`; with FFmpeg nothing is running here (the
        // stream could not be fetched), so try again.
        return effectiveBackend(for: item) == .ffmpeg || fromStart || otherStream(than: last)
    }

    /// Fraction watched (0...1) from the locally saved position, or nil when unknown/unstarted.
    func progress(for item: MediaItem) -> Double? {
        let pos = defaults.double(forKey: "pos.\(item.id)")
        guard pos > 0 else { return nil }
        let savedDuration = defaults.double(forKey: "dur.\(item.id)")
        let totalSeconds: Double
        if savedDuration > 0 {
            totalSeconds = savedDuration
        } else if let minutes = item.runtimeMinutes, minutes > 0 {
            totalSeconds = Double(minutes) * 60
        } else {
            return nil
        }
        return min(1, pos / totalSeconds)
    }

    /// Recently played items that were left part-way through.
    var continueWatching: [MediaItem] {
        recents.filter { (progress(for: $0) ?? 0) > 0.02 }
    }

    /// Fetch anything the item needs just before playback (YouTube stream URLs expire,
    /// SMB ports change per launch, WebDAV credentials live in Keychain, Nuvio links expire).
    func resolve(_ item: MediaItem) async throws -> MediaItem {
        switch item.source {
        case .youtube:
            // Always: a YouTube item kept in recents carries stream URLs that expire within
            // hours and a local playlist file that is gone after a relaunch, so playing it from
            // Home failed silently until this re-resolved every time.
            return try await youtube.resolve(item)
        case .nuvio:
            return try await nuvio.resolve(item, preferredSubtitleLanguage: preferredSubtitleLanguage)
        case .nas:
            return nas.resolve(item)
        default:
            return item
        }
    }

    func url(for item: MediaItem) -> URL? {
        effectiveBackend(for: item) == .ffmpeg ? (item.directURL ?? item.avPlayerURL) : (item.avPlayerURL ?? item.directURL)
    }

    // MARK: - Recents & progress

    private static func stripCredentials(from url: URL?) -> URL? {
        guard let url, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if comps.user != nil || comps.password != nil {
            comps.user = nil
            comps.password = nil
            return comps.url ?? url
        }
        return url
    }

    func noteStarted(_ item: MediaItem) {
        var sanitized = item
        let hadHeaders = sanitized.httpHeaders != nil
        sanitized.httpHeaders = nil
        sanitized.directURL = Self.stripCredentials(from: sanitized.directURL)
        sanitized.avPlayerURL = Self.stripCredentials(from: sanitized.avPlayerURL)
        if sanitized.nuvioStream?.addonID != nil {
            sanitized.nuvioStream?.addonBase = ""
        }
        if hadHeaders {
            sanitized.nuvioStream?.resolvedAt = nil
        }
        recents.removeAll { $0.id == sanitized.id }
        recents.insert(sanitized, at: 0)
        if recents.count > 20 { recents.removeLast(recents.count - 20) }
        if let data = try? JSONEncoder().encode(recents) { defaults.set(data, forKey: "lib.recents") }
    }

    /// Locally remembered position (seconds); server-known position wins when newer is unknown.
    func savedPosition(for item: MediaItem) -> Double? {
        let local = defaults.double(forKey: "pos.\(item.id)")
        if local > 0 { return local }
        return item.serverResumeSeconds
    }

    func clearPosition(for item: MediaItem) {
        let had = defaults.double(forKey: "pos.\(item.id)") > 0
        defaults.removeObject(forKey: "pos.\(item.id)")
        defaults.removeObject(forKey: "dur.\(item.id)")
        if had { objectWillChange.send() }
    }

    func savePosition(_ seconds: Double, duration: Double, for item: MediaItem) {
        guard seconds.isFinite else { return }
        let validDuration = duration.isFinite && duration > 0 ? duration : 0
        let hadPos = defaults.double(forKey: "pos.\(item.id)") > 0
        // Near the end (>= 90%, end credits) counts as finished: clear so Continue Watching
        // drops the item and the next play starts fresh.
        if validDuration > 0, seconds >= validDuration * Self.watchedThreshold || seconds < 15 {
            if seconds >= validDuration * Self.watchedThreshold {
                defaults.set(true, forKey: "watched.\(item.id)")
            }
            defaults.removeObject(forKey: "pos.\(item.id)")
            defaults.removeObject(forKey: "dur.\(item.id)")
            if hadPos { objectWillChange.send() }
        } else {
            let clamped = max(0, seconds)
            defaults.set(clamped, forKey: "pos.\(item.id)")
            if validDuration > 0 {
                defaults.set(validDuration, forKey: "dur.\(item.id)")
            }
            if !hadPos && clamped > 0 { objectWillChange.send() }
        }
    }

    /// Whether this device has locally recorded completion (>= 90%) for an item (used for NAS rows).
    func isWatchedLocally(_ item: MediaItem) -> Bool {
        defaults.bool(forKey: "watched.\(item.id)")
    }

    /// Tell the server where we are (Jellyfin Continue Watching, Plex On Deck).
    func report(_ item: MediaItem, position: Double, duration: Double, state: PlaybackReportState) async {
        guard !DemoData.isEnabled else { return }
        switch item.source {
        case .jellyfin:
            await jellyfin.reportPlayback(itemId: String(item.id.dropFirst("jellyfin:".count)), positionSeconds: position, durationSeconds: duration, state: state)
        case .plex:
            await plex.reportPlayback(ratingKey: String(item.id.dropFirst("plex:".count)), positionSeconds: position, durationSeconds: duration, state: state)
        default: break
        }
        // The server now knows the new position / watched state: Continue Watching and
        // Recently Watched change, so fetch the rows again.
        if state == .stopped, item.source == .plex || item.source == .jellyfin {
            await refreshShelves(item.source)
        }
    }

    /// Mark an item watched or unwatched on Plex / Jellyfin and refresh Continue Watching.
    @discardableResult
    func markWatched(_ item: MediaItem, watched: Bool) async -> Bool {
        if watched {
            clearPosition(for: item)
            defaults.set(true, forKey: "watched.\(item.id)")
        } else {
            defaults.removeObject(forKey: "watched.\(item.id)")
        }
        guard !DemoData.isEnabled else { return true }
        let ok: Bool
        switch item.source {
        case .plex:
            if watched { plex.removeItemFromContinueWatchingShelf(id: item.id) }
            ok = await plex.setWatched(ratingKey: String(item.id.dropFirst("plex:".count)), watched: watched)
        case .jellyfin:
            if watched { jellyfin.removeItemFromContinueWatchingShelf(id: item.id) }
            ok = await jellyfin.setWatched(itemId: String(item.id.dropFirst("jellyfin:".count)), watched: watched)
        default:
            return false
        }
        if ok { await refreshShelves(item.source) }
        return ok
    }

    /// True if `item` currently appears in local Continue Watching or its server's Continue Watching shelf.
    func isInContinueWatching(_ item: MediaItem) -> Bool {
        if (progress(for: item) ?? 0) > 0.02 { return true }
        if item.serverResumeSeconds ?? 0 > 0 { return true }
        return shelves(for: item.source)
            .first(where: { $0.kind == .continueWatching })?
            .items.contains(where: { $0.id == item.id }) ?? false
    }

    /// Removes an item from both local Continue Watching and (for Plex/Jellyfin) the server's
    /// Continue Watching / On Deck row without marking it watched.
    func removeFromContinueWatching(_ item: MediaItem) async {
        clearPosition(for: item)
        guard !DemoData.isEnabled else {
            if item.source == .plex { plex.removeItemFromContinueWatchingShelf(id: item.id) }
            if item.source == .jellyfin { jellyfin.removeItemFromContinueWatchingShelf(id: item.id) }
            return
        }
        switch item.source {
        case .plex:
            let key = String(item.id.dropFirst("plex:".count))
            _ = await plex.removeFromContinueWatching(ratingKey: key, showKey: item.parentShowKey)
            await refreshShelves(.plex)
        case .jellyfin:
            let itemId = String(item.id.dropFirst("jellyfin:".count))
            _ = await jellyfin.removeFromContinueWatching(itemId: itemId)
            await refreshShelves(.jellyfin)
        default:
            break
        }
    }

    func details(for item: MediaItem) async -> MediaDetails? {
        switch item.source {
        case .plex: return await plex.details(for: item)
        case .jellyfin: return await jellyfin.details(for: item)
        default: return nil
        }
    }

    func markers(for item: MediaItem) async -> [MediaMarker] {
        switch item.source {
        case .plex: return await plex.markers(for: item)
        case .jellyfin: return await jellyfin.markers(for: item)
        default: return []
        }
    }

    /// The item after `item` in its source's list (for autoplay).
    /// Episodes of a series, from whichever server it lives on.
    func episodes(of show: MediaItem, refresh: Bool = false) async throws -> [MediaItem] {
        guard let key = show.showKey ?? show.parentShowKey else { return [] }
        return try await episodes(showKey: key, source: show.source, refresh: refresh)
    }

    func episodes(showKey key: String, source: MediaSource, refresh: Bool = false) async throws -> [MediaItem] {
        switch source {
        case .plex: return try await plex.episodes(showKey: key, refresh: refresh)
        case .jellyfin: return try await jellyfin.episodes(showKey: key, refresh: refresh)
        default: return []
        }
    }

    func registerNASFolder(_ items: [MediaItem]) {
        nasFolderQueue = items
    }

    func next(after item: MediaItem) -> MediaItem? {
        if item.source == .nas {
            guard let i = nasFolderQueue.firstIndex(of: item), i + 1 < nasFolderQueue.count else { return nil }
            return nasFolderQueue[i + 1]
        }
        if item.isEpisode, item.source == .plex { return plex.nextEpisode(after: item) }
        if item.isEpisode, item.source == .jellyfin { return jellyfin.nextEpisode(after: item) }
        let list = items(for: item.source).filter { (showEpisodes || !$0.isEpisode) && !$0.isShow }
        guard let i = list.firstIndex(of: item), i + 1 < list.count else { return nil }
        return list[i + 1]
    }

    /// Resolve the next episode for a Nuvio series (async because it queries stream addons).
    func nextNuvioEpisode(after item: MediaItem) async -> MediaItem? {
        await nuvio.resolveNextEpisode(after: item, preferredSubtitleLanguage: preferredSubtitleLanguage)
    }

    /// Movies and series featuring the given actor in a Plex or Jellyfin library.
    func items(featuringActor name: String, source: MediaSource) async -> [MediaItem] {
        switch source {
        case .plex: return await plex.items(featuringActor: name)
        case .jellyfin: return await jellyfin.items(featuringActor: name)
        default: return []
        }
    }

    /// Local in-memory search across a loaded Plex / Jellyfin / YouTube source (for Unified Home Search).
    func searchLocal(query: String, source: MediaSource) -> [MediaItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return items(for: source).filter { item in
            item.title.localizedCaseInsensitiveContains(q)
                || (item.subtitle?.localizedCaseInsensitiveContains(q) ?? false)
                || (item.showTitle?.localizedCaseInsensitiveContains(q) ?? false)
                || (item.genres?.contains { $0.localizedCaseInsensitiveContains(q) } ?? false)
        }
    }

    // MARK: - Projection (VR)

    func projectionOverride(for item: MediaItem) -> ScreenProjection? {
        ScreenProjection(rawValue: defaults.string(forKey: "proj.\(item.id)") ?? "")
    }

    func setProjectionOverride(_ p: ScreenProjection?, for item: MediaItem) {
        objectWillChange.send()
        if let p { defaults.set(p.rawValue, forKey: "proj.\(item.id)") } else { defaults.removeObject(forKey: "proj.\(item.id)") }
    }

    func effectiveProjection(for item: MediaItem) -> ScreenProjection {
        projectionOverride(for: item) ?? item.projection ?? .flat
    }

    // MARK: - 3D

    /// Per-item user override for the stereo format (`.auto` = use detection).
    func stereoOverride(for item: MediaItem) -> StereoFormat {
        StereoFormat(rawValue: defaults.string(forKey: "stereo.\(item.id)") ?? "") ?? .auto
    }

    func setStereoOverride(_ f: StereoFormat, for item: MediaItem) {
        objectWillChange.send()
        if f == .auto { defaults.removeObject(forKey: "stereo.\(item.id)") } else { defaults.set(f.rawValue, forKey: "stereo.\(item.id)") }
    }

    /// What we will actually use for playback.
    func effectiveStereo(for item: MediaItem) -> StereoFormat {
        let o = stereoOverride(for: item)
        if o != .auto { return o }
        return item.stereo ?? .mono
    }

    /// MV-HEVC needs AVPlayer (our FFmpeg path decodes only the base view); everything else honours the setting.
    func effectiveBackend(for item: MediaItem) -> PlayerBackend {
        if effectiveStereo(for: item) == .mvHEVC { return .avplayer }
        if item.source == .nas || item.source == .nuvio { return .ffmpeg }   // smb://, basic auth, addon streams
        return backend
    }
}

extension Error {
    /// The request was called off (view gone, newer search), which is not worth an error message.
    /// `URLSession` reports that as `URLError.cancelled`, not as `CancellationError`.
    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}
