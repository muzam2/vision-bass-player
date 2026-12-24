import Foundation
import SwiftUI

/// Plex client: PIN sign-in via plex.tv (no password typed into the app), server discovery
/// through plex.tv resources, then library listing and direct-play URLs from the server.
///
/// Sign-in flow: `beginPinSignIn()` shows a 4-character code; the user enters it at
/// https://plex.tv/link on any device; we poll until the PIN is claimed and keep the token.
@MainActor
final class PlexClient: ObservableObject, MediaServerClient {
    let source: MediaSource = .plex
    private let defaults = UserDefaults.standard
    private let clientId: String

    @Published private var token: String {
        didSet {
            if token.isEmpty { Keychain.delete("plex.token") } else { Keychain.set(token, for: "plex.token") }
            defaults.removeObject(forKey: "plex.token")
        }
    }
    @Published var serverURL: String { didSet { defaults.set(serverURL, forKey: "plex.server") } }
    @Published var serverName: String { didSet { defaults.set(serverName, forKey: "plex.serverName") } }
    /// Per-server token (differs from the account token for servers shared with you).
    @Published private var serverToken: String {
        didSet {
            if serverToken.isEmpty { Keychain.delete("plex.serverToken") } else { Keychain.set(serverToken, for: "plex.serverToken") }
            defaults.removeObject(forKey: "plex.serverToken")
        }
    }

    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var servers: [PlexServer] = []
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    /// Episodes fetched per series (`showKey`), for the series page and autoplay-next.
    @Published private(set) var episodesByShow: [String: [MediaItem]] = [:]
    /// Bumped by each library load so a superseded load stops publishing.
    private var loadGeneration = 0
    /// Home-page rows (Continue Watching, Recently Added, ...), see `loadShelves()`.
    @Published private(set) var shelves: [Shelf] = []
    @Published private(set) var isLoadingShelves = false
    private var shelfGeneration = 0
    /// Bumped by each `connect(to:)` so overlapping server selections don't race.
    private var connectGeneration = 0
    /// Movie and TV sections of the connected server (cached by the library load).
    private var sections: [PlexDirectory] = []
    /// Cached intro/credits markers per ratingKey.
    private var markersCache: [String: [MediaMarker]] = [:]
    private let playbackSessionId = UUID().uuidString

    // PIN flow state.
    @Published private(set) var pinCode: String?
    @Published private(set) var isAwaitingPin = false
    private var pinId: Int?
    private var pinTask: Task<Void, Never>?

    private static func loadSecret(key: String, defaults: UserDefaults) -> String {
        if let saved = Keychain.get(key), !saved.isEmpty {
            defaults.removeObject(forKey: key)
            return saved
        }
        if let legacy = defaults.string(forKey: key), !legacy.isEmpty {
            Keychain.set(legacy, for: key)
            defaults.removeObject(forKey: key)
            return legacy
        }
        return ""
    }

    init() {
        token = Self.loadSecret(key: "plex.token", defaults: defaults)
        serverURL = defaults.string(forKey: "plex.server") ?? ""
        serverName = defaults.string(forKey: "plex.serverName") ?? ""
        serverToken = Self.loadSecret(key: "plex.serverToken", defaults: defaults)
        if let id = defaults.string(forKey: "plex.clientId") {
            clientId = id
        } else {
            clientId = UUID().uuidString
            defaults.set(clientId, forKey: "plex.clientId")
        }
        // CI end-to-end tests can't complete the plex.tv/link PIN flow; they inject a token.
        // (After all stored properties are set, so `token` may be read.)
        if token.isEmpty, let t = ProcessInfo.processInfo.environment["BASSPLAYER_PLEX_TOKEN"], !t.isEmpty {
            token = t
        }
    }

    var isSignedIn: Bool { demoMode || !token.isEmpty }
    var hasServer: Bool { demoMode || !serverURL.isEmpty }

    /// Simulator screenshots: show sample items without plex.tv (see DemoData).
    private(set) var demoMode = false
    func enableDemo(items: [MediaItem], serverName: String, shelves: [Shelf] = []) {
        demoMode = true
        self.serverName = serverName
        self.items = items
        self.shelves = shelves
    }

    private var plexHeaders: [String: String] {
        [
            "Accept": "application/json",
            "X-Plex-Product": "Bass Player",
            "X-Plex-Version": "0.2.0",
            "X-Plex-Client-Identifier": clientId,
            "X-Plex-Platform": "Apple",
            "X-Plex-Device": "Apple",
            "X-Plex-Device-Name": "Bass Player",
        ]
    }

    /// Token to use against the selected media server.
    private var effectiveServerToken: String { serverToken.isEmpty ? token : serverToken }

    private func request(_ url: URL, method: String = "GET") -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        for (k, v) in plexHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let host = url.host?.lowercased() ?? ""
        let isPlexTV = host == "plex.tv" || host.hasSuffix(".plex.tv")
        let t = isPlexTV ? token : effectiveServerToken
        if !t.isEmpty { req.setValue(t, forHTTPHeaderField: "X-Plex-Token") }
        return req
    }

    /// Nonisolated so that decoding (megabytes of JSON for a big library) happens off the main
    /// thread; decoding on the main actor froze the UI.
    nonisolated private func send<T: Decodable & Sendable>(_ req: URLRequest, as: T.Type) async throws -> T {
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw PlexError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw PlexError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - PIN sign-in

    func beginPinSignIn() {
        pinTask?.cancel()
        errorMessage = nil
        isAwaitingPin = true
        pinCode = nil
        pinTask = Task { [weak self] in
            guard let self else { return }
            do {
                var comps = URLComponents(string: "https://plex.tv/api/v2/pins")!
                comps.queryItems = [.init(name: "strong", value: "false")]
                let created = try await send(request(comps.url!, method: "POST"), as: PlexPin.self)
                try Task.checkCancellation()
                pinId = created.id
                pinCode = created.code
                // Poll until claimed (plex.tv PINs live ~15 minutes).
                for _ in 0..<180 {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .seconds(5))
                    let url = URL(string: "https://plex.tv/api/v2/pins/\(created.id)")!
                    let pin: PlexPin
                    do {
                        pin = try await send(request(url), as: PlexPin.self)
                    } catch is URLError {
                        continue
                    } catch PlexError.http(let code, _) where code == 429 || code >= 500 {
                        continue            // plex.tv is busy; the code is still good
                    }
                    try Task.checkCancellation()
                    if let t = pin.authToken, !t.isEmpty {
                        token = t
                        isAwaitingPin = false
                        pinCode = nil
                        await discoverServers()
                        return
                    }
                }
                errorMessage = "Plex code expired. Try again."
            } catch {
                // Cancelled: a newer sign-in may already own the code on screen.
                if Task.isCancelled || error.isCancellation { return }
                errorMessage = "Plex sign-in failed: \(error.localizedDescription)"
            }
            pinCode = nil
            isAwaitingPin = false
        }
    }

    func cancelPinSignIn() {
        pinTask?.cancel()
        isAwaitingPin = false
        pinCode = nil
    }

    func signOut() {
        pinTask?.cancel()
        loadGeneration += 1
        shelfGeneration += 1
        connectGeneration += 1
        token = ""
        serverURL = ""
        serverName = ""
        serverToken = ""
        servers = []
        items = []
        shelves = []
        sections = []
        episodesByShow = [:]
        markersCache = [:]
        isBusy = false
        isLoadingShelves = false
        isAwaitingPin = false
        pinCode = nil
    }

    // MARK: - Servers

    func discoverServers() async {
        guard isSignedIn else { return }
        isBusy = true; defer { isBusy = false }
        do {
            var comps = URLComponents(string: "https://plex.tv/api/v2/resources")!
            comps.queryItems = [.init(name: "includeHttps", value: "1"), .init(name: "includeRelay", value: "1")]
            let resources = try await send(request(comps.url!), as: [PlexResource].self)
            servers = resources
                .filter { $0.provides.split(separator: ",").contains("server") }
                .map { r in
                    // Preference order: LAN, then any direct, then relay. Which one is actually
                    // reachable is decided by probing in connect(to:); plex.tv's "local" flag
                    // also covers Docker-internal and stale addresses.
                    let conns = r.connections ?? []
                    let ordered = conns.filter { $0.local && !$0.relay } + conns.filter { !$0.local && !$0.relay } + conns.filter(\.relay)
                    // Each LAN https://a-b-c-d.<id>.plex.direct address also gets a plain
                    // http://a.b.c.d:port twin: routers with DNS-rebinding protection (OpenWrt's
                    // default) refuse to resolve plex.direct names to private IPs.
                    var uris: [String] = []
                    for c in ordered {
                        uris.append(c.uri)
                        if c.local, !c.relay, c.IPv6 != true, let ip = c.address, let port = c.port {
                            uris.append("http://\(ip):\(port)")
                        }
                    }
                    var seen = Set<String>()
                    uris = uris.filter { seen.insert($0).inserted }
                    return PlexServer(id: r.clientIdentifier, name: r.name, uri: uris.first ?? "", accessToken: r.accessToken, connections: uris)
                }
                .filter { !$0.uri.isEmpty }
            let current = servers.first { $0.name == serverName } ?? servers.first
            if let current {
                await connect(to: current)
            }
        } catch {
            if error.isCancellation { return }
            errorMessage = "Plex: could not list servers: \(error.localizedDescription)"
        }
    }

    func select(server: PlexServer) {
        Task { await connect(to: server) }
    }

    /// Probe every connection of the server at once and use the first, in preference order,
    /// that answers /identity. Fixes "no route to host" from an unreachable advertised address.
    func connect(to server: PlexServer) async {
        connectGeneration += 1
        let generation = connectGeneration
        let candidates = server.connections.isEmpty ? [server.uri] : server.connections
        let reachable = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, uri) in candidates.enumerated() {
                group.addTask { (i, await Self.answers(uri)) }
            }
            var ok = Set<Int>()
            for await (i, up) in group where up { ok.insert(i) }
            return ok
        }
        guard generation == connectGeneration else { return }
        guard let index = candidates.indices.first(where: reachable.contains) else {
            let hosts = candidates.compactMap { URL(string: $0)?.host }.joined(separator: ", ")
            errorMessage = "Plex: \(server.name) didn't answer on any of its addresses (\(hosts))."
            return
        }
        let chosenURL = candidates[index]
        if serverURL != chosenURL || serverName != server.name {
            sections = []
            shelves = []
            episodesByShow = [:]
        }
        if serverName != server.name {
            // Another server: its rating keys mean other films.
            items = []
            markersCache = [:]
        }
        serverName = server.name
        serverToken = server.accessToken ?? ""
        serverURL = chosenURL
        await loadLibrary(rediscoverOnNetworkError: false)
        guard generation == connectGeneration else { return }
        await loadShelves()
    }

    nonisolated private static func answers(_ uri: String) async -> Bool {
        guard let url = URL(string: uri)?.appendingPathComponent("identity") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 3)
        req.httpMethod = "GET"
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return http.statusCode == 200 || http.value(forHTTPHeaderField: "X-Plex-Protocol") != nil
    }

    // MARK: - Library

    /// MediaServerClient entry point (protocol requirements can't carry default arguments).
    func loadLibrary() async {
        await loadLibrary(rediscoverOnNetworkError: true)
    }

    /// Series are listed as one card each (episodes load when a series is opened) and movies
    /// arrive in pages that are shown as they land. The old single request for every episode
    /// of every show was 134 MB of JSON on the owner's server: the spinner never ended.
    func loadLibrary(rediscoverOnNetworkError: Bool) async {
        guard isSignedIn, !demoMode, let base = URL(string: serverURL) else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isBusy = true
        defer { if generation == loadGeneration { isBusy = false } }
        errorMessage = nil
        // A refresh keeps the current grid until the new list is complete; a first load
        // shows each page as it arrives.
        let progressive = items.isEmpty
        do {
            let sections = try await send(request(base.appendingPathComponent("library/sections")), as: PlexContainer<PlexDirectory>.self)
            let dirs = (sections.MediaContainer.Directory ?? []).filter { $0.type == "movie" || $0.type == "show" }
            self.sections = dirs
            var all: [MediaItem] = []
            func publish() {
                guard generation == loadGeneration else { return }
                items = all.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            }
            // Series first: one small request per section, and the grid fills in under a second.
            for dir in dirs.sorted(by: { ($0.type == "show" ? 0 : 1) < ($1.type == "show" ? 0 : 1) }) {
                let isShow = dir.type == "show"
                var start = 0
                while true {
                    try Task.checkCancellation()
                    guard generation == loadGeneration else { return }
                    let url = Self.listURL(base: base, section: dir.key, type: isShow ? 2 : 1, sort: "titleSort", start: start, size: Self.pageSize)
                    let page = try await send(request(url), as: PlexContainer<PlexMetadata>.self)
                    let metas = page.MediaContainer.Metadata ?? []
                    for m in metas {
                        if let item = isShow ? showItem(from: m, base: base) : mediaItem(from: m, base: base) { all.append(item) }
                    }
                    if progressive { publish() }
                    start += metas.count
                    let total = page.MediaContainer.totalSize ?? start
                    if metas.isEmpty || start >= total { break }
                }
            }
            publish()
        } catch {
            guard generation == loadGeneration, !error.isCancellation else { return }
            // A saved address can go stale (server moved, Docker IP, VPN off): re-probe once.
            if rediscoverOnNetworkError, error is URLError {
                isBusy = false
                await discoverServers()
                return
            }
            errorMessage = "Plex: could not load library: \(error.localizedDescription)"
        }
    }

    nonisolated static let pageSize = 500

    /// `/library/sections/<key>/all` for one page, title-sorted, without the cast/genre/etc.
    /// elements the app never shows.
    nonisolated private static func listURL(base: URL, section: String, type: Int, sort: String, start: Int, size: Int) -> URL {
        var comps = URLComponents(url: base.appendingPathComponent("library/sections/\(section)/all"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [
            .init(name: "type", value: String(type)),          // 1 = movie, 2 = show, 4 = episode
            .init(name: "sort", value: sort),
            .init(name: "includeGuids", value: "0"),
            .init(name: "excludeElements", value: "Country,Director,Writer,Role,Collection,Label,Producer,Similar,Field,Image,UltraBlurColors,Guid"),
            .init(name: "X-Plex-Container-Start", value: String(start)),
            .init(name: "X-Plex-Container-Size", value: String(size)),
        ]
        return comps.url!
    }

    private func tokened(_ path: String, base: URL) -> URL? {
        guard var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [.init(name: "X-Plex-Token", value: effectiveServerToken)]
        return comps.url
    }

    private func showItem(from m: PlexMetadata, base: URL) -> MediaItem? {
        guard m.type == "show" else { return nil }
        let count = m.leafCount.map { "\($0) episode\($0 == 1 ? "" : "s")" }
        var mi = MediaItem(
            id: "plex:show:\(m.ratingKey)", source: .plex, title: m.title,
            subtitle: [m.year.map(String.init), count].compactMap { $0 }.joined(separator: " · "),
            overview: m.summary, runtimeMinutes: nil, posterURL: m.thumb.flatMap { tokened($0, base: base) },
            directURL: nil, avPlayerURL: nil, container: nil, videoCodec: nil, audioCodec: nil,
            audioChannels: nil, videoRange: nil, isEpisode: false, width: nil, height: nil, stereo: nil)
        mi.showKey = m.ratingKey
        mi.artURL = m.art.flatMap { tokened($0, base: base) }
        mi.year = m.year
        mi.addedAt = m.addedAt
        mi.rating = m.audienceRating ?? m.rating
        let showGenres = (m.Genre ?? []).map(\.tag)
        if !showGenres.isEmpty { mi.genres = showGenres }
        if let total = m.leafCount, total > 0, let viewed = m.viewedLeafCount {
            mi.isWatched = viewed >= total
        }
        return mi
    }

    /// Every episode of a series in season/episode order (cached; refetched on `refresh`).
    func episodes(of show: MediaItem, refresh: Bool = false) async throws -> [MediaItem] {
        guard let key = show.showKey ?? show.parentShowKey else { return [] }
        return try await episodes(showKey: key, refresh: refresh)
    }

    func episodes(showKey key: String, refresh: Bool = false) async throws -> [MediaItem] {
        if !refresh, let cached = episodesByShow[key] { return cached }
        guard let base = URL(string: serverURL) else { return [] }
        var comps = URLComponents(url: base.appendingPathComponent("library/metadata/\(key)/allLeaves"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [.init(name: "includeGuids", value: "0")]
        let page = try await send(request(comps.url!), as: PlexContainer<PlexMetadata>.self)
        let eps = (page.MediaContainer.Metadata ?? []).compactMap { mediaItem(from: $0, base: base) }
        episodesByShow[key] = eps
        return eps
    }

    /// The episode after `item` in its series, if that series' episodes have been fetched.
    func nextEpisode(after item: MediaItem) -> MediaItem? {
        guard let key = item.parentShowKey, let eps = episodesByShow[key],
              let i = eps.firstIndex(where: { $0.id == item.id }), i + 1 < eps.count else { return nil }
        return eps[i + 1]
    }

    private func mediaItem(from m: PlexMetadata, base: URL) -> MediaItem? {
        guard let media = m.Media?.first, let part = media.Part?.first else { return nil }
        func tokened(_ path: String) -> URL? { self.tokened(path, base: base) }
        let direct = tokened(part.key)
        // Episodes: series poster for poster rows, the episode still as 16:9 art.
        let poster = (m.type == "episode" ? (m.grandparentThumb ?? m.thumb) : m.thumb).flatMap { tokened($0) }

        var subtitle: String?
        if m.type == "episode" {
            let s = m.parentIndex.map { String(format: "S%02d", $0) } ?? ""
            let e = m.index.map { String(format: "E%02d", $0) } ?? ""
            subtitle = "\(m.grandparentTitle ?? "") · \(s)\(e)"
        } else if let y = m.year {
            subtitle = String(y)
        }

        let videoStream = part.Stream?.first { $0.streamType == 1 }
        let audioStream = part.Stream?.first { $0.streamType == 2 && ($0.selected ?? false) } ?? part.Stream?.first { $0.streamType == 2 }
        let range = Self.videoRange(for: videoStream)

        var subs: [URL] = []
        for st in part.Stream ?? [] where st.streamType == 3 {
            if let k = st.key, let u = tokened(k) { subs.append(u) }
        }
        var mi = MediaItem(
            id: "plex:\(m.ratingKey)",
            source: .plex,
            title: m.title,
            subtitle: subtitle,
            overview: m.summary,
            runtimeMinutes: m.duration.map { $0 / 60_000 },
            posterURL: poster,
            directURL: direct,
            avPlayerURL: direct,     // Plex transcoding for AVPlayer is not wired; use the FFmpeg backend.
            container: part.container ?? media.container,
            videoCodec: media.videoCodec,
            audioCodec: audioStream?.codec ?? media.audioCodec,
            audioChannels: audioStream?.channels ?? media.audioChannels,
            videoRange: range,
            isEpisode: m.type == "episode",
            width: media.width,
            height: media.height,
            stereo: StereoFormat.detect(name: m.title, path: part.file, width: media.width, height: media.height, codecTag: nil)
        )
        mi.projection = ScreenProjection.detect(name: m.title, path: part.file)
        if mi.projection != nil, mi.stereo == nil { mi.stereo = ScreenProjection.detectStereoForVR(name: m.title, path: part.file) }
        mi.subtitleURLs = subs
        if m.type == "episode" {
            mi.parentShowKey = m.grandparentRatingKey
            mi.season = m.parentIndex
            mi.episodeNumber = m.index
            mi.showTitle = m.grandparentTitle
            mi.artURL = m.thumb.flatMap { tokened($0) }
        } else {
            mi.artURL = m.art.flatMap { tokened($0) }
        }
        if let vo = m.viewOffset, vo > 0 { mi.serverResumeSeconds = Double(vo) / 1000 }
        mi.year = m.year
        mi.addedAt = m.addedAt
        mi.rating = m.audienceRating ?? m.rating
        let itemGenres = (m.Genre ?? []).map(\.tag)
        if !itemGenres.isEmpty { mi.genres = itemGenres }
        mi.isWatched = (m.viewCount ?? 0) > 0
        return mi
    }

    private static func videoRange(for stream: PlexMetadata.Stream?) -> String? {
        if let cp = stream?.colorPrimaries, cp.contains("2020") {
            if let tf = stream?.colorTrc, tf.contains("arib") { return "HLG" }
            if stream?.DOVIPresent == true { return "Dolby Vision" }
            return "HDR10"
        } else if stream?.DOVIPresent == true {
            return "Dolby Vision"
        }
        return nil
    }

    private static func versionLabel(width: Int?, height: Int?, videoCodec: String?, videoRange: String?,
                                     audioCodec: String?, audioChannels: Int?, container: String?, index: Int) -> String {
        var parts: [String] = []
        if let w = width, let h = height, w > 0, h > 0 {
            if w >= 3500 || h >= 2000 { parts.append("4K") }
            else if w >= 1800 || h >= 1000 { parts.append("1080p") }
            else if w >= 1200 || h >= 700 { parts.append("720p") }
            else { parts.append("\(h)p") }
        }
        if let vc = videoCodec, !vc.isEmpty { parts.append(vc.uppercased()) }
        if let vr = videoRange, !vr.isEmpty, vr.uppercased() != "SDR" { parts.append(vr) }
        if let ac = audioCodec, !ac.isEmpty {
            let ch = audioChannels.map { $0 == 6 ? " 5.1" : $0 == 8 ? " 7.1" : $0 == 2 ? " 2.0" : $0 == 1 ? " 1.0" : " \($0)ch" } ?? ""
            parts.append("\(ac.uppercased())\(ch)")
        }
        if parts.isEmpty, let c = container, !c.isEmpty { parts.append(c.uppercased()) }
        return parts.isEmpty ? "Version \(index + 1)" : parts.joined(separator: " · ")
    }

    // MARK: - Playback reporting (On Deck / resume / scrobble on the server)

    func reportPlayback(ratingKey: String, positionSeconds: Double, durationSeconds: Double, state: PlaybackReportState) async {
        guard isSignedIn, !demoMode, positionSeconds.isFinite, let base = URL(string: serverURL),
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        comps.path = "/:/timeline"
        let posMs = Int(max(0, positionSeconds) * 1000)
        let durMs = durationSeconds.isFinite ? Int(max(0, durationSeconds) * 1000) : 0
        comps.queryItems = [
            .init(name: "identifier", value: "com.plexapp.plugins.library"),
            .init(name: "ratingKey", value: ratingKey),
            .init(name: "key", value: "/library/metadata/\(ratingKey)"),
            .init(name: "state", value: state == .stopped ? "stopped" : "playing"),
            .init(name: "time", value: "\(posMs)"),
            .init(name: "duration", value: "\(durMs)"),
        ]
        if let url = comps.url {
            var req = request(url)
            req.setValue(playbackSessionId, forHTTPHeaderField: "X-Plex-Session-Identifier")
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    DiagLog.log("Plex timeline HTTP \(http.statusCode) for \(ratingKey) state=\(state)", "plex")
                }
            } catch {
                DiagLog.log("Plex timeline failed: \(error.localizedDescription)", "plex")
            }
        }
        // Explicitly scrobble when stopped at >= 90% so Plex marks the item watched,
        // clears it from Continue Watching / On Deck and advances to the next episode.
        if state == .stopped, durationSeconds.isFinite, durationSeconds > 0, positionSeconds >= durationSeconds * 0.90 {
            _ = await setWatched(ratingKey: ratingKey, watched: true)
        }
    }

    @discardableResult
    func setWatched(ratingKey: String, watched: Bool) async -> Bool {
        guard isSignedIn, !demoMode, let base = URL(string: serverURL),
              var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return false }
        comps.path = watched ? "/:/scrobble" : "/:/unscrobble"
        comps.queryItems = [
            .init(name: "identifier", value: "com.plexapp.plugins.library"),
            .init(name: "key", value: ratingKey),
        ]
        guard let url = comps.url else { return false }
        do {
            let (_, resp) = try await URLSession.shared.data(for: request(url))
            if let http = resp as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    DiagLog.log("Plex \(watched ? "scrobble" : "unscrobble") ok for \(ratingKey)", "plex")
                    return true
                }
                DiagLog.log("Plex \(watched ? "scrobble" : "unscrobble") HTTP \(http.statusCode) for \(ratingKey)", "plex")
            }
        } catch {
            DiagLog.log("Plex \(watched ? "scrobble" : "unscrobble") failed: \(error.localizedDescription)", "plex")
        }
        return false
    }

    /// Removes a movie or TV episode from Plex's Continue Watching hub (matching Plex Web's
    /// "Remove from Continue Watching" action) and clears any partial resume offset.
    @discardableResult
    func removeFromContinueWatching(ratingKey: String, showKey: String? = nil) async -> Bool {
        removeItemFromContinueWatchingShelf(id: "plex:\(ratingKey)")
        guard isSignedIn, !demoMode, let base = URL(string: serverURL) else { return false }

        func callRemove(key: String) async -> Bool {
            guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return false }
            comps.path = "/actions/removeFromContinueWatching"
            comps.queryItems = [.init(name: "ratingKey", value: key)]
            guard let url = comps.url else { return false }
            do {
                let (_, resp) = try await URLSession.shared.data(for: request(url, method: "PUT"))
                if let http = resp as? HTTPURLResponse {
                    if (200..<300).contains(http.statusCode) {
                        DiagLog.log("Plex removeFromContinueWatching ok for \(key)", "plex")
                        return true
                    }
                    DiagLog.log("Plex removeFromContinueWatching HTTP \(http.statusCode) for \(key)", "plex")
                }
            } catch {
                DiagLog.log("Plex removeFromContinueWatching failed: \(error.localizedDescription)", "plex")
            }
            return false
        }

        // Clear any partial viewOffset first so older PMS versions without the action endpoint
        // also drop partially watched items from On Deck / Continue Watching.
        await reportPlayback(ratingKey: ratingKey, positionSeconds: 0, durationSeconds: 0, state: .stopped)
        var ok = await callRemove(key: ratingKey)
        if !ok, let showKey, !showKey.isEmpty, showKey != ratingKey {
            ok = await callRemove(key: showKey)
        }
        return ok
    }

    func removeItemFromContinueWatchingShelf(id: String) {
        shelves = shelves.compactMap { shelf in
            guard shelf.kind == .continueWatching else { return shelf }
            let remaining = shelf.items.filter { $0.id != id }
            return remaining.isEmpty ? nil : Shelf(kind: shelf.kind, items: remaining)
        }
    }

    // MARK: - Rich details & intro/credits markers

    func details(for item: MediaItem) async -> MediaDetails? {
        guard isSignedIn, !demoMode, let base = URL(string: serverURL),
              item.source == .plex else { return nil }
        let ratingKey = String(item.id.dropFirst("plex:".count))
        guard !ratingKey.isEmpty,
              var comps = URLComponents(url: base.appendingPathComponent("library/metadata/\(ratingKey)"), resolvingAgainstBaseURL: false) else { return nil }
        comps.queryItems = [.init(name: "includeMarkers", value: "1")]
        guard let url = comps.url else { return nil }
        do {
            let page = try await send(request(url), as: PlexContainer<PlexMetadata>.self)
            guard let m = page.MediaContainer.Metadata?.first else { return nil }
            let parsedMarkers = parseMarkers(from: m)
            markersCache[ratingKey] = parsedMarkers

            let refreshed = mediaItem(from: m, base: base) ?? item
            let tokened: (String) -> URL? = { path in
                if path.hasPrefix("http://") || path.hasPrefix("https://") { return URL(string: path) }
                guard var c = URLComponents(url: base.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))), resolvingAgainstBaseURL: false) else { return nil }
                c.queryItems = [.init(name: "X-Plex-Token", value: self.effectiveServerToken)]
                return c.url
            }

            let streams = m.Media?.first?.Part?.first?.Stream ?? []
            let audioTracks: [String] = streams.filter { $0.streamType == 2 }.map { st in
                if let label = st.extendedDisplayTitle ?? st.displayTitle, !label.isEmpty { return label }
                var parts: [String] = []
                if let lang = st.language, !lang.isEmpty { parts.append(lang) }
                if let codec = st.codec { parts.append(codec.uppercased()) }
                if let ch = st.channels { parts.append(ch == 6 ? "5.1" : ch == 8 ? "7.1" : ch == 2 ? "2.0" : "\(ch)ch") }
                return parts.isEmpty ? "Audio" : parts.joined(separator: " · ")
            }
            let subtitleTracks: [String] = streams.filter { $0.streamType == 3 }.map { st in
                if let label = st.extendedDisplayTitle ?? st.displayTitle, !label.isEmpty { return label }
                var parts: [String] = []
                if let lang = st.language, !lang.isEmpty { parts.append(lang) }
                if let codec = st.codec { parts.append(codec.uppercased()) }
                return parts.isEmpty ? "Subtitle" : parts.joined(separator: " · ")
            }
            let cast: [MediaDetails.CastMember] = (m.Role ?? []).prefix(16).enumerated().map { idx, role in
                MediaDetails.CastMember(
                    id: "\(idx)-\(role.tag)",
                    name: role.tag,
                    role: role.role,
                    thumbURL: role.thumb.flatMap(tokened)
                )
            }
            let backdrop = (m.type == "episode" ? (m.grandparentArt ?? m.art ?? m.thumb) : (m.art ?? m.thumb)).flatMap(tokened)
            var versions: [MediaVersion] = []
            if let medias = m.Media, medias.count > 1 {
                for (idx, media) in medias.enumerated() {
                    guard let part = media.Part?.first else { continue }
                    let direct = tokened(part.key)
                    let vStream = part.Stream?.first { $0.streamType == 1 }
                    let aStream = part.Stream?.first { $0.streamType == 2 && ($0.selected ?? false) } ?? part.Stream?.first { $0.streamType == 2 }
                    let vRange = Self.videoRange(for: vStream)
                    let vCodec = media.videoCodec ?? vStream?.codec
                    let aCodec = aStream?.codec ?? media.audioCodec
                    let aChannels = aStream?.channels ?? media.audioChannels
                    let container = part.container ?? media.container
                    let label = Self.versionLabel(
                        width: media.width, height: media.height,
                        videoCodec: vCodec, videoRange: vRange,
                        audioCodec: aCodec, audioChannels: aChannels,
                        container: container, index: idx
                    )
                    versions.append(MediaVersion(
                        id: "\(idx)-\(part.key)",
                        label: label,
                        directURL: direct,
                        avPlayerURL: direct,
                        container: container,
                        videoCodec: vCodec,
                        audioCodec: aCodec,
                        audioChannels: aChannels,
                        videoRange: vRange,
                        width: media.width,
                        height: media.height
                    ))
                }
            }
            return MediaDetails(
                item: refreshed,
                tagline: m.tagline,
                contentRating: m.contentRating,
                rating: m.audienceRating ?? m.rating,
                year: m.year,
                airedDate: m.originallyAvailableAt,
                studio: m.studio,
                genres: (m.Genre ?? []).map(\.tag),
                directors: (m.Director ?? []).map(\.tag),
                writers: (m.Writer ?? []).map(\.tag),
                cast: cast,
                audioTracks: audioTracks,
                subtitleTracks: subtitleTracks,
                isWatched: (m.viewCount ?? 0) > 0,
                markers: parsedMarkers,
                backdropURL: backdrop,
                versions: versions
            )
        } catch {
            DiagLog.log("Plex details failed for \(ratingKey): \(error.localizedDescription)", "plex")
            return nil
        }
    }

    func markers(for item: MediaItem) async -> [MediaMarker] {
        guard isSignedIn, !demoMode, item.source == .plex else { return [] }
        let ratingKey = String(item.id.dropFirst("plex:".count))
        if let cached = markersCache[ratingKey] { return cached }
        guard let d = await details(for: item) else { return [] }
        return d.markers
    }

    private func parseMarkers(from m: PlexMetadata) -> [MediaMarker] {
        (m.Marker ?? []).compactMap { mk in
            guard let startMs = mk.startTimeOffset, let endMs = mk.endTimeOffset, endMs > startMs else { return nil }
            let kind: MediaMarker.Kind
            switch mk.type?.lowercased() {
            case "intro": kind = .intro
            case "credits": kind = .credits
            default: return nil
            }
            return MediaMarker(kind: kind, start: Double(startMs) / 1000, end: Double(endMs) / 1000)
        }
    }

    /// Movies and series in this Plex library featuring the given actor.
    func items(featuringActor name: String) async -> [MediaItem] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isSignedIn, !demoMode, let base = URL(string: serverURL) else { return [] }
        if sections.isEmpty {
            if let all = try? await send(request(base.appendingPathComponent("library/sections")), as: PlexContainer<PlexDirectory>.self) {
                sections = (all.MediaContainer.Directory ?? []).filter { $0.type == "movie" || $0.type == "show" }
            }
        }
        var found: [PlexMetadata] = []
        // 1) Query /hubs/search for matching actor directories (and follow their key).
        if var comps = URLComponents(url: base.appendingPathComponent("hubs/search"), resolvingAgainstBaseURL: false) {
            comps.queryItems = [
                .init(name: "query", value: trimmed),
                .init(name: "limit", value: "40"),
                .init(name: "includeGuids", value: "0"),
            ]
            if let url = comps.url, let page = try? await send(request(url), as: PlexHubContainer.self) {
                let hubs = page.MediaContainer.Hub ?? []
                for hub in hubs where hub.type?.lowercased() == "actor" {
                    for dir in hub.Directory ?? [] {
                        let label = dir.tag ?? dir.title ?? ""
                        guard label.localizedCaseInsensitiveCompare(trimmed) == .orderedSame else { continue }
                        guard let keyPath = dir.fastKey ?? dir.key, !keyPath.isEmpty else { continue }
                        if let actorURL = URL(string: keyPath, relativeTo: base)?.absoluteURL,
                           let res = try? await send(request(actorURL), as: PlexContainer<PlexMetadata>.self) {
                            found.append(contentsOf: res.MediaContainer.Metadata ?? [])
                        }
                    }
                }
            }
        }
        // 2) Fallback: query each movie/show section directly with ?actor=<name>.
        if found.isEmpty {
            for dir in sections {
                let typeVal = dir.type == "show" ? "2" : "1"
                guard var comps = URLComponents(url: base.appendingPathComponent("library/sections/\(dir.key)/all"), resolvingAgainstBaseURL: false) else { continue }
                comps.queryItems = [
                    .init(name: "type", value: typeVal),
                    .init(name: "actor", value: trimmed),
                    .init(name: "includeGuids", value: "0"),
                    .init(name: "X-Plex-Container-Size", value: "50"),
                ]
                if let url = comps.url,
                   let res = try? await send(request(url), as: PlexContainer<PlexMetadata>.self) {
                    found.append(contentsOf: res.MediaContainer.Metadata ?? [])
                }
            }
        }
        return found.compactMap { m in
            m.type == "show" ? showItem(from: m, base: base) : mediaItem(from: m, base: base)
        }.uniquedByID
    }
}

// MARK: - Home rows

extension PlexClient {
    nonisolated static let shelfSize = 24
    static let shelfKinds: [Shelf.Kind] = [.continueWatching, .recentlyAddedMovies, .recentlyAddedShows,
                                           .recentlyReleasedMovies, .recentlyReleasedEpisodes, .recentlyWatched]

    private static var todayDayInt: Int {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return (c.year ?? 9999) * 10_000 + (c.month ?? 12) * 100 + (c.day ?? 31)
    }

    /// Fill every Home row at once. A row whose request fails is left out (and logged) rather
    /// than failing the page; the previous rows stay on screen until the new set is complete.
    func loadShelves() async {
        guard isSignedIn, !demoMode, let base = URL(string: serverURL) else { return }
        shelfGeneration += 1
        let generation = shelfGeneration
        isLoadingShelves = true
        defer { if generation == shelfGeneration { isLoadingShelves = false } }
        if sections.isEmpty {
            do {
                let all = try await send(request(base.appendingPathComponent("library/sections")), as: PlexContainer<PlexDirectory>.self)
                guard generation == shelfGeneration else { return }
                sections = (all.MediaContainer.Directory ?? []).filter { $0.type == "movie" || $0.type == "show" }
            } catch {
                DiagLog.log("Plex sections failed: \(error.localizedDescription)", "plex")
            }
        }
        var found: [Shelf.Kind: [MediaItem]] = [:]
        await withTaskGroup(of: (Shelf.Kind, [MediaItem]?).self) { group in
            for kind in Self.shelfKinds {
                group.addTask { @MainActor in
                    do { return (kind, try await self.shelfItems(kind, limit: Self.shelfSize)) } catch {
                        DiagLog.log("Plex row \(kind.rawValue) failed: \(error.localizedDescription)", "plex")
                        return (kind, nil)
                    }
                }
            }
            for await (kind, items) in group { if let items { found[kind] = items } }
        }
        guard generation == shelfGeneration else { return }
        shelves = Self.shelfKinds.compactMap { kind in
            guard let items = found[kind], !items.isEmpty else { return nil }
            return Shelf(kind: kind, items: items)
        }
    }

    /// The items of one row, newest first (`limit` 24 for the Home row, more for "See all").
    func shelfItems(_ kind: Shelf.Kind, limit: Int) async throws -> [MediaItem] {
        if demoMode { return shelves.first { $0.kind == kind }?.items ?? [] }
        guard let base = URL(string: serverURL) else { return [] }
        if sections.isEmpty {
            let all = try await send(request(base.appendingPathComponent("library/sections")), as: PlexContainer<PlexDirectory>.self)
            sections = (all.MediaContainer.Directory ?? []).filter { $0.type == "movie" || $0.type == "show" }
        }
        let movies = sections.filter { $0.type == "movie" }.map(\.key)
        let shows = sections.filter { $0.type == "show" }.map(\.key)
        let today = Self.todayDayInt
        let metas: [PlexMetadata]
        switch kind {
        case .continueWatching:
            metas = try await continueWatching(base: base, limit: limit)
        case .upNext:
            metas = []                                   // Plex folds Up Next into Continue Watching
        case .recentlyAddedMovies:
            metas = try await merged(base: base, sections: movies, type: 1, sort: "addedAt:desc", limit: limit) { $0.addedAt }
        case .recentlyAddedShows:
            // Series ordered by their newest episode, as Plex's own "Recently Added TV" does.
            metas = try await merged(base: base, sections: shows, type: 2, sort: "episode.addedAt:desc",
                                     fallbackSort: "addedAt:desc", limit: limit, key: nil)
        case .recentlyReleasedMovies:
            metas = try await merged(base: base, sections: movies, type: 1, sort: "originallyAvailableAt:desc", limit: limit) {
                guard let day = $0.releaseDay, day <= today else { return nil }
                return day
            }
        case .recentlyReleasedEpisodes:
            metas = try await merged(base: base, sections: shows, type: 4, sort: "originallyAvailableAt:desc", limit: limit) {
                guard let day = $0.releaseDay, day <= today else { return nil }
                return day
            }
        case .recentlyWatched:
            let m = try await merged(base: base, sections: movies, type: 1, sort: "lastViewedAt:desc", limit: limit) { $0.lastViewedAt }
            let e = try await merged(base: base, sections: shows, type: 4, sort: "lastViewedAt:desc", limit: limit) { $0.lastViewedAt }
            metas = Array((m + e).sorted { ($0.lastViewedAt ?? 0) > ($1.lastViewedAt ?? 0) }.prefix(limit))
        }
        return metas.compactMap { m in m.type == "show" ? showItem(from: m, base: base) : mediaItem(from: m, base: base) }.uniquedByID
    }

    /// Continue Watching = in-progress items + next episodes (Plex's merged "On Deck"). Newer
    /// servers expose it as a hub; `/library/onDeck` is the long-standing equivalent.
    private func continueWatching(base: URL, limit: Int) async throws -> [PlexMetadata] {
        var anySucceeded = false
        var lastError: Error?
        for (path, sizeParam) in [("hubs/continueWatching", "count"), ("library/onDeck", "X-Plex-Container-Size")] {
            guard var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { continue }
            comps.queryItems = [.init(name: sizeParam, value: String(limit)), .init(name: "includeGuids", value: "0")]
            guard let url = comps.url else { continue }
            do {
                let page = try await send(request(url), as: PlexHubContainer.self)
                anySucceeded = true
                lastError = nil
                let metas = (page.MediaContainer.Metadata ?? []) + (page.MediaContainer.Hub ?? []).flatMap { $0.Metadata ?? [] }
                let playable = metas.filter { $0.Media?.first?.Part?.first != nil }
                if !playable.isEmpty { return Array(playable.prefix(limit)) }
            } catch {
                lastError = error
            }
        }
        if !anySucceeded, let lastError { throw lastError }
        return []
    }

    /// One sorted page per section, merged: by `key` (newest first, items without it dropped)
    /// or, without a key, interleaved rank by rank.
    private func merged(base: URL, sections keys: [String], type: Int, sort: String, fallbackSort: String? = nil,
                        limit: Int, key: ((PlexMetadata) -> Int?)?) async throws -> [PlexMetadata] {
        var lists: [[PlexMetadata]] = []
        for section in keys {
            let url = Self.listURL(base: base, section: section, type: type, sort: sort, start: 0, size: limit)
            do {
                lists.append(try await send(request(url), as: PlexContainer<PlexMetadata>.self).MediaContainer.Metadata ?? [])
            } catch {
                guard let fallbackSort else { throw error }
                let url = Self.listURL(base: base, section: section, type: type, sort: fallbackSort, start: 0, size: limit)
                lists.append(try await send(request(url), as: PlexContainer<PlexMetadata>.self).MediaContainer.Metadata ?? [])
            }
        }
        if let key {
            let dated = lists.joined().compactMap { m in key(m).map { (m, $0) } }
            return Array(dated.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0))
        }
        var out: [PlexMetadata] = []
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count { out.append(list[rank]) }
        }
        return Array(out.prefix(limit))
    }
}

// MARK: - Models

struct PlexServer: Identifiable, Hashable {
    let id: String
    let name: String
    let uri: String
    let accessToken: String?
    let connections: [String]
}

private struct PlexPin: Decodable, Sendable {
    let id: Int
    let code: String
    let authToken: String?
}

private struct PlexResource: Decodable, Sendable {
    let name: String
    let clientIdentifier: String
    let provides: String
    let accessToken: String?
    let connections: [Connection]?
    struct Connection: Decodable, Sendable {
        let uri: String
        let local: Bool
        let relay: Bool
        let address: String?
        let port: Int?
        let IPv6: Bool?
    }
}

private struct PlexContainer<T: Decodable & Sendable>: Decodable, Sendable {
    let MediaContainer: Inner
    struct Inner: Decodable, Sendable {
        let Directory: [T]?
        let Metadata: [T]?
        let totalSize: Int?
    }
}

/// A response that carries items directly (`/library/onDeck`) or inside hubs (`/hubs/...`).
private struct PlexHubContainer: Decodable, Sendable {
    let MediaContainer: Inner
    struct Inner: Decodable, Sendable {
        let Metadata: [PlexMetadata]?
        let Hub: [Hub]?
    }
    struct Hub: Decodable, Sendable {
        let type: String?
        let Metadata: [PlexMetadata]?
        let Directory: [HubDirectory]?
    }
    struct HubDirectory: Decodable, Sendable {
        let key: String?
        let fastKey: String?
        let tag: String?
        let title: String?
    }
}

private struct PlexDirectory: Decodable, Sendable {
    let key: String
    let title: String
    let type: String
}

private struct PlexMetadata: Decodable, Sendable {
    let ratingKey: String
    let title: String
    let type: String
    let year: Int?
    let summary: String?
    let thumb: String?
    let duration: Int?
    let grandparentTitle: String?
    let grandparentRatingKey: String?
    let leafCount: Int?
    let viewedLeafCount: Int?
    let parentIndex: Int?
    let index: Int?
    let viewOffset: Int?
    let art: String?
    let grandparentThumb: String?
    let addedAt: Int?
    let lastViewedAt: Int?
    let originallyAvailableAt: String?
    let tagline: String?
    let contentRating: String?
    let rating: Double?
    let audienceRating: Double?
    let studio: String?
    let viewCount: Int?
    let grandparentArt: String?
    let Genre: [Tag]?
    let Director: [Tag]?
    let Writer: [Tag]?
    let Role: [RoleTag]?
    let Marker: [MarkerTag]?
    let Media: [Media]?

    struct Tag: Decodable, Sendable { let tag: String }
    struct RoleTag: Decodable, Sendable { let tag: String; let role: String?; let thumb: String? }
    struct MarkerTag: Decodable, Sendable { let type: String?; let startTimeOffset: Int?; let endTimeOffset: Int? }

    /// "2024-03-01" → 20240301, for sorting merged sections by release date.
    var releaseDay: Int? {
        guard let d = originallyAvailableAt else { return nil }
        return Int(d.prefix(10).replacingOccurrences(of: "-", with: ""))
    }

    struct Media: Decodable, Sendable {
        let container: String?
        let videoCodec: String?
        let audioCodec: String?
        let audioChannels: Int?
        let width: Int?
        let height: Int?
        let Part: [Part]?
    }
    struct Part: Decodable, Sendable {
        let key: String
        let file: String?
        let container: String?
        let Stream: [Stream]?
    }
    struct Stream: Decodable, Sendable {
        let streamType: Int
        let key: String?
        let codec: String?
        let channels: Int?
        let selected: Bool?
        let colorPrimaries: String?
        let colorTrc: String?
        let DOVIPresent: Bool?
        let displayTitle: String?
        let extendedDisplayTitle: String?
        let language: String?
    }
}

enum PlexError: LocalizedError {
    case badResponse, http(Int, String)
    var errorDescription: String? {
        switch self {
        case .badResponse: return "Unexpected response from Plex."
        case .http(let code, let body): return "HTTP \(code) \(body.prefix(200))"
        }
    }
}
