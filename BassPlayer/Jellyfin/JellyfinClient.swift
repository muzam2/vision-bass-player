import Foundation
import SwiftUI

/// Minimal Jellyfin REST client: sign in, list movies + episodes, build stream URLs.
/// Jellyfin API reference: https://api.jellyfin.org
@MainActor
final class JellyfinClient: ObservableObject, MediaServerClient {
    let source: MediaSource = .jellyfin
    private let defaults = UserDefaults.standard

    @Published var serverURL: String { didSet { defaults.set(serverURL, forKey: "jf.server") } }
    @Published var username: String { didSet { defaults.set(username, forKey: "jf.username") } }
    @Published private var storedToken: String {
        didSet {
            if storedToken.isEmpty {
                Keychain.delete("jf.token")
            } else {
                Keychain.set(storedToken, for: "jf.token")
            }
            defaults.removeObject(forKey: "jf.token")
        }
    }
    @Published private var storedUserId: String { didSet { defaults.set(storedUserId, forKey: "jf.userId") } }
    private let deviceId: String

    @Published private(set) var items: [MediaItem] = []
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    /// Episodes fetched per series (`showKey` = Jellyfin series id).
    @Published private(set) var episodesByShow: [String: [MediaItem]] = [:]
    private var loadGeneration = 0
    /// Home-page rows (Continue Watching, Next Up, Recently Added, ...), see `loadShelves()`.
    @Published private(set) var shelves: [Shelf] = []
    @Published private(set) var isLoadingShelves = false
    private var shelfGeneration = 0
    /// Cached intro/credits markers per itemId.
    private var markersCache: [String: [MediaMarker]] = [:]

    init() {
        serverURL = defaults.string(forKey: "jf.server") ?? ""
        username = defaults.string(forKey: "jf.username") ?? ""
        if let saved = Keychain.get("jf.token"), !saved.isEmpty {
            storedToken = saved
            defaults.removeObject(forKey: "jf.token")
        } else if let legacy = defaults.string(forKey: "jf.token"), !legacy.isEmpty {
            storedToken = legacy
            Keychain.set(legacy, for: "jf.token")
            defaults.removeObject(forKey: "jf.token")
        } else {
            storedToken = ""
        }
        storedUserId = defaults.string(forKey: "jf.userId") ?? ""
        if let id = defaults.string(forKey: "jf.deviceId") {
            deviceId = id
        } else {
            deviceId = UUID().uuidString
            defaults.set(deviceId, forKey: "jf.deviceId")
        }
    }

    var isSignedIn: Bool { demoMode || (!storedToken.isEmpty && !storedUserId.isEmpty) }

    /// Simulator screenshots: show sample items without a server (see DemoData).
    private(set) var demoMode = false
    func enableDemo(items: [MediaItem], server: String, shelves: [Shelf] = []) {
        demoMode = true
        serverURL = server
        self.items = items
        self.shelves = shelves
    }
    var accessToken: String? { storedToken.isEmpty ? nil : storedToken }

    private var baseURL: URL? {
        var s = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let lower = s.lowercased()
        if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s),
              let host = url.host, !host.isEmpty,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.url != nil else { return nil }
        return url
    }

    private func makeURL(base: URL, path: String, query: [URLQueryItem] = []) -> URL? {
        guard var comps = URLComponents(url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false) else { return nil }
        if !query.isEmpty { comps.queryItems = query }
        return comps.url
    }

    private var authorizationHeader: String {
        var h = "MediaBrowser Client=\"BassPlayer\", Device=\"Apple\", DeviceId=\"\(deviceId)\", Version=\"0.2.0\""
        if let t = accessToken { h += ", Token=\"\(t)\"" }
        return h
    }

    private func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET", body: Encodable? = nil) throws -> URLRequest {
        guard let base = baseURL, let url = makeURL(base: base, path: path, query: query) else { throw JellyfinError.noServer }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(AnyEncodable(body))
        }
        return req
    }

    /// Nonisolated so large JSON pages decode off the main thread.
    nonisolated private func send<T: Decodable & Sendable>(_ req: URLRequest, as: T.Type) async throws -> T {
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw JellyfinError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw JellyfinError.http(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Auth

    func signIn(password: String) async {
        isBusy = true; defer { isBusy = false }
        errorMessage = nil
        do {
            struct Body: Encodable { let Username: String; let Pw: String }
            let req = try request("Users/AuthenticateByName", method: "POST", body: Body(Username: username, Pw: password))
            let result = try await send(req, as: AuthResult.self)
            storedToken = result.AccessToken
            storedUserId = result.User.Id
            await loadLibrary()
            await loadShelves()
        } catch {
            errorMessage = "Jellyfin sign-in failed: \(error.localizedDescription)"
        }
    }

    func signOut() {
        loadGeneration += 1
        shelfGeneration += 1
        storedToken = ""
        storedUserId = ""
        items = []
        shelves = []
        episodesByShow = [:]
        markersCache = [:]
        isBusy = false
        isLoadingShelves = false
    }

    // MARK: - Library

    static let pageSize = 500
    private static let itemFields = "MediaSources,Overview,ProductionYear,RunTimeTicks,SeriesName,ParentIndexNumber,IndexNumber,Path,Video3DFormat,UserData,Genres,DateCreated,CommunityRating,OfficialRating"
    /// Rows mix series and playable items, so they ask for both sets of fields.
    private static let shelfFields = itemFields + ",ChildCount,RecursiveItemCount"

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static func parseUnixSeconds(_ raw: String?) -> Int? {
        guard let raw, !raw.isEmpty else { return nil }
        if let d = isoFractional.date(from: raw) ?? isoPlain.date(from: raw) {
            return Int(d.timeIntervalSince1970)
        }
        return nil
    }

    /// Series come as one card each (episodes load when a series is opened); movies arrive in
    /// pages of 500 and are shown as they land. Fetching every episode of every show in one
    /// request, as before, meant minutes of spinner on a large library.
    func loadLibrary() async {
        guard isSignedIn, !demoMode else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isBusy = true
        defer { if generation == loadGeneration { isBusy = false } }
        errorMessage = nil
        let progressive = items.isEmpty
        do {
            var all: [MediaItem] = []
            func publish() {
                guard generation == loadGeneration else { return }
                items = all.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            }
            // Series first (small), then movies page by page.
            let seriesReq = try request("Users/\(storedUserId)/Items", query: [
                .init(name: "IncludeItemTypes", value: "Series"),
                .init(name: "Recursive", value: "true"),
                .init(name: "SortBy", value: "SortName"),
                .init(name: "SortOrder", value: "Ascending"),
                .init(name: "Fields", value: "Overview,ProductionYear,ChildCount,RecursiveItemCount,UserData,Genres,DateCreated,CommunityRating,OfficialRating"),
            ])
            let series = try await send(seriesReq, as: ItemsPage.self)
            guard generation == loadGeneration else { return }
            all.append(contentsOf: series.Items.compactMap { showItem(from: $0) })
            if progressive { publish() }

            var start = 0
            while true {
                try Task.checkCancellation()
                let req = try request("Users/\(storedUserId)/Items", query: [
                    .init(name: "IncludeItemTypes", value: "Movie"),
                    .init(name: "Recursive", value: "true"),
                    .init(name: "SortBy", value: "SortName"),
                    .init(name: "SortOrder", value: "Ascending"),
                    .init(name: "StartIndex", value: String(start)),
                    .init(name: "Limit", value: String(Self.pageSize)),
                    .init(name: "Fields", value: Self.itemFields),
                ])
                let page = try await send(req, as: ItemsPage.self)
                guard generation == loadGeneration else { return }
                all.append(contentsOf: page.Items.compactMap { mediaItem(from: $0) })
                if progressive { publish() }
                start += page.Items.count
                let total = page.TotalRecordCount ?? start
                if page.Items.isEmpty || start >= total { break }
            }
            publish()
        } catch {
            guard generation == loadGeneration, !error.isCancellation else { return }
            errorMessage = "Jellyfin: could not load library: \(error.localizedDescription)"
        }
    }

    private func showItem(from item: JellyfinItem) -> MediaItem? {
        guard let base = baseURL, accessToken != nil else { return nil }
        let posterURL = makeURL(base: base, path: "Items/\(item.Id)/Images/Primary", query: [
            .init(name: "maxHeight", value: "450"),
            .init(name: "quality", value: "90"),
        ])
        let count = (item.RecursiveItemCount ?? item.ChildCount).map { "\($0) episode\($0 == 1 ? "" : "s")" }
        var mi = MediaItem(
            id: "jellyfin:show:\(item.Id)", source: .jellyfin, title: item.Name,
            subtitle: [item.ProductionYear.map(String.init), count].compactMap { $0 }.joined(separator: " · "),
            overview: item.Overview, runtimeMinutes: nil, posterURL: posterURL,
            directURL: nil, avPlayerURL: nil, container: nil, videoCodec: nil, audioCodec: nil,
            audioChannels: nil, videoRange: nil, isEpisode: false, width: nil, height: nil, stereo: nil)
        mi.showKey = item.Id
        mi.artURL = backdropURL(for: item, base: base)
        mi.year = item.ProductionYear
        mi.addedAt = Self.parseUnixSeconds(item.DateCreated)
        mi.rating = item.CommunityRating
        if let g = item.Genres, !g.isEmpty { mi.genres = g }
        mi.isWatched = item.UserData?.Played
        return mi
    }

    /// The item's backdrop (or, for an episode without one, nothing: its still is the art).
    private func backdropURL(for item: JellyfinItem, base: URL) -> URL? {
        guard !(item.BackdropImageTags ?? []).isEmpty else { return nil }
        return makeURL(base: base, path: "Items/\(item.Id)/Images/Backdrop/0", query: [
            .init(name: "maxWidth", value: "960"),
            .init(name: "quality", value: "85"),
        ])
    }

    /// Every episode of a series in season/episode order (cached; `refresh` refetches).
    func episodes(showKey key: String, refresh: Bool = false) async throws -> [MediaItem] {
        if !refresh, let cached = episodesByShow[key] { return cached }
        let req = try request("Shows/\(key)/Episodes", query: [
            .init(name: "userId", value: storedUserId),
            .init(name: "Fields", value: Self.itemFields),
        ])
        let page = try await send(req, as: ItemsPage.self)
        let eps = page.Items.compactMap { mediaItem(from: $0) }
            .sorted { ($0.season ?? 0, $0.episodeNumber ?? 0) < ($1.season ?? 0, $1.episodeNumber ?? 0) }
        episodesByShow[key] = eps
        return eps
    }

    func nextEpisode(after item: MediaItem) -> MediaItem? {
        guard let key = item.parentShowKey, let eps = episodesByShow[key],
              let i = eps.firstIndex(where: { $0.id == item.id }), i + 1 < eps.count else { return nil }
        return eps[i + 1]
    }

    private func mediaItem(from item: JellyfinItem) -> MediaItem? {
        guard let base = baseURL, let token = accessToken else { return nil }
        let mediaSource = item.MediaSources?.first
        let streams = mediaSource?.MediaStreams ?? []
        let video = streams.first { $0.Type == "Video" }
        let audio = streams.first { $0.Type == "Audio" && ($0.IsDefault ?? false) } ?? streams.first { $0.Type == "Audio" }
        let container = (mediaSource?.Container ?? item.Container)?.lowercased()

        // Episodes: the series poster in poster rows, the episode's own image as 16:9 art.
        let posterId = (item.Type == "Episode" ? item.SeriesId : nil) ?? item.Id
        let posterURL = makeURL(base: base, path: "Items/\(posterId)/Images/Primary", query: [
            .init(name: "maxHeight", value: "450"),
            .init(name: "quality", value: "90"),
        ])
        let stillURL = makeURL(base: base, path: "Items/\(item.Id)/Images/Primary", query: [
            .init(name: "maxWidth", value: "960"),
            .init(name: "quality", value: "85"),
        ])

        // Direct play of the original file.
        let directURL = makeURL(base: base, path: "Videos/\(item.Id)/stream", query: [
            .init(name: "static", value: "true"),
            .init(name: "mediaSourceId", value: mediaSource?.Id ?? item.Id),
            .init(name: "api_key", value: token),
        ])

        // AVPlayer path: MP4/MOV play directly, everything else is remuxed/transcoded server-side.
        let avFriendly = Self.playsInAVPlayer(container)
        let avURL: URL?
        if avFriendly {
            avURL = directURL
        } else {
            avURL = makeURL(base: base, path: "Videos/\(item.Id)/stream.mp4", query: [
                .init(name: "static", value: "false"),
                .init(name: "mediaSourceId", value: mediaSource?.Id ?? item.Id),
                .init(name: "api_key", value: token),
                .init(name: "DeviceId", value: deviceId),
                .init(name: "Container", value: "mp4"),
                .init(name: "VideoCodec", value: "hevc,h264"),
                .init(name: "AudioCodec", value: "eac3,ac3,aac"),
                .init(name: "MaxAudioChannels", value: "6"),
                .init(name: "AllowVideoStreamCopy", value: "true"),
                .init(name: "AllowAudioStreamCopy", value: "true"),
            ])
        }

        var subtitle: String?
        if item.Type == "Episode", let series = item.SeriesName {
            let s = item.ParentIndexNumber.map { String(format: "S%02d", $0) } ?? ""
            let e = item.IndexNumber.map { String(format: "E%02d", $0) } ?? ""
            subtitle = "\(series) · \(s)\(e)"
        } else if let y = item.ProductionYear {
            subtitle = String(y)
        }

        // External subtitle files the server can deliver as-is.
        var subs: [URL] = []
        for (i, st) in streams.enumerated() where st.Type == "Subtitle" && (st.IsExternal ?? false) {
            let idx = st.Index ?? i
            let ext = (st.Codec ?? "srt").lowercased() == "ass" ? "ass" : "srt"
            if let u = makeURL(base: base, path: "Videos/\(item.Id)/\(mediaSource?.Id ?? item.Id)/Subtitles/\(idx)/Stream.\(ext)", query: [
                .init(name: "api_key", value: token),
            ]) {
                subs.append(u)
            }
        }
        let name = item.Name
        let path = item.Path ?? mediaSource?.Path
        var mi = MediaItem(
            id: "jellyfin:\(item.Id)",
            source: .jellyfin,
            title: item.Name,
            subtitle: subtitle,
            overview: item.Overview,
            runtimeMinutes: item.RunTimeTicks.map { Int($0 / 10_000_000 / 60) },
            posterURL: posterURL,
            directURL: directURL,
            avPlayerURL: avURL,
            container: container,
            videoCodec: video?.Codec,
            audioCodec: audio?.Codec,
            audioChannels: audio?.Channels,
            videoRange: video?.VideoRangeType ?? video?.VideoRange,
            isEpisode: item.Type == "Episode",
            width: video?.Width,
            height: video?.Height,
            stereo: StereoFormat.fromJellyfin(item.Video3DFormat)
                ?? StereoFormat.detect(name: name, path: path, width: video?.Width, height: video?.Height, codecTag: video?.CodecTag)
        )
        mi.projection = ScreenProjection.detect(name: name, path: path)
        if mi.projection != nil, mi.stereo == nil { mi.stereo = ScreenProjection.detectStereoForVR(name: name, path: path) }
        mi.subtitleURLs = subs
        if item.Type == "Episode" {
            mi.parentShowKey = item.SeriesId
            mi.season = item.ParentIndexNumber
            mi.episodeNumber = item.IndexNumber
            mi.showTitle = item.SeriesName
            mi.artURL = stillURL
        } else {
            mi.artURL = backdropURL(for: item, base: base)
        }
        if let ticks = item.UserData?.PlaybackPositionTicks, ticks > 0 { mi.serverResumeSeconds = Double(ticks) / 10_000_000 }
        mi.year = item.ProductionYear
        mi.addedAt = Self.parseUnixSeconds(item.DateCreated)
        mi.rating = item.CommunityRating
        if let g = item.Genres, !g.isEmpty { mi.genres = g }
        mi.isWatched = item.UserData?.Played
        return mi
    }

    /// Jellyfin may name the whole format family, e.g. "mov,mp4,m4a,3gp,3g2,mj2".
    private static func playsInAVPlayer(_ container: String?) -> Bool {
        (container ?? "").lowercased().split(separator: ",")
            .contains { ["mp4", "m4v", "mov"].contains($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func streamURLs(itemId: String, mediaSourceId: String, container: String?, base: URL, token: String) -> (direct: URL?, avPlayer: URL?) {
        let directURL = makeURL(base: base, path: "Videos/\(itemId)/stream", query: [
            .init(name: "static", value: "true"),
            .init(name: "mediaSourceId", value: mediaSourceId),
            .init(name: "api_key", value: token),
        ])
        let avFriendly = Self.playsInAVPlayer(container)
        if avFriendly { return (directURL, directURL) }
        let avURL = makeURL(base: base, path: "Videos/\(itemId)/stream.mp4", query: [
            .init(name: "static", value: "false"),
            .init(name: "mediaSourceId", value: mediaSourceId),
            .init(name: "api_key", value: token),
            .init(name: "DeviceId", value: deviceId),
            .init(name: "Container", value: "mp4"),
            .init(name: "VideoCodec", value: "hevc,h264"),
            .init(name: "AudioCodec", value: "eac3,ac3,aac"),
            .init(name: "MaxAudioChannels", value: "6"),
            .init(name: "AllowVideoStreamCopy", value: "true"),
            .init(name: "AllowAudioStreamCopy", value: "true"),
        ])
        return (directURL, avURL)
    }

    private static func versionLabel(width: Int?, height: Int?, videoCodec: String?, videoRange: String?,
                                     audioCodec: String?, audioChannels: Int?, container: String?, fallbackName: String?, index: Int) -> String {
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
        if parts.isEmpty, let n = fallbackName, !n.isEmpty { return n }
        if parts.isEmpty, let c = container, !c.isEmpty { parts.append(c.uppercased()) }
        return parts.isEmpty ? "Version \(index + 1)" : parts.joined(separator: " · ")
    }

    // MARK: - Playback reporting (Continue Watching / watched on the server)

    func reportPlayback(itemId: String, positionSeconds: Double, durationSeconds: Double = 0, state: PlaybackReportState) async {
        guard isSignedIn, !demoMode, positionSeconds.isFinite else { return }
        let ticks = Int64(max(0, positionSeconds) * 10_000_000)
        let path: String
        switch state {
        case .started: path = "Sessions/Playing"
        case .progress: path = "Sessions/Playing/Progress"
        case .stopped: path = "Sessions/Playing/Stopped"
        }
        struct Body: Encodable { let ItemId: String; let PositionTicks: Int64; let IsPaused: Bool; let PlayMethod: String }
        if let req = try? request(path, method: "POST", body: Body(ItemId: itemId, PositionTicks: ticks, IsPaused: false, PlayMethod: "DirectPlay")) {
            do {
                let (_, resp) = try await URLSession.shared.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    DiagLog.log("Jellyfin \(path) HTTP \(http.statusCode) for \(itemId)", "jellyfin")
                }
            } catch {
                DiagLog.log("Jellyfin \(path) failed: \(error.localizedDescription)", "jellyfin")
            }
        }
        if state == .stopped, durationSeconds.isFinite, durationSeconds > 0, positionSeconds >= durationSeconds * 0.90 {
            _ = await setWatched(itemId: itemId, watched: true)
        }
    }

    @discardableResult
    func setWatched(itemId: String, watched: Bool) async -> Bool {
        guard isSignedIn, !demoMode, !storedUserId.isEmpty else { return false }
        guard let req = try? request("Users/\(storedUserId)/PlayedItems/\(itemId)", method: watched ? "POST" : "DELETE") else { return false }
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    DiagLog.log("Jellyfin mark \(watched ? "watched" : "unwatched") ok for \(itemId)", "jellyfin")
                    return true
                }
                DiagLog.log("Jellyfin mark \(watched ? "watched" : "unwatched") HTTP \(http.statusCode) for \(itemId)", "jellyfin")
            }
        } catch {
            DiagLog.log("Jellyfin mark \(watched ? "watched" : "unwatched") failed: \(error.localizedDescription)", "jellyfin")
        }
        return false
    }

    /// Clears playback progress on Jellyfin so the item leaves Continue Watching (`IsResumable`).
    @discardableResult
    func removeFromContinueWatching(itemId: String) async -> Bool {
        removeItemFromContinueWatchingShelf(id: "jellyfin:\(itemId)")
        guard isSignedIn, !demoMode else { return false }
        await reportPlayback(itemId: itemId, positionSeconds: 0, durationSeconds: 0, state: .stopped)
        DiagLog.log("Jellyfin cleared resume position for \(itemId)", "jellyfin")
        return true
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
        guard isSignedIn, !demoMode, !storedUserId.isEmpty, let base = baseURL, item.source == .jellyfin else { return nil }
        let itemId = String(item.id.dropFirst("jellyfin:".count))
        guard !itemId.isEmpty else { return nil }
        async let fetchedMarkers = markers(for: item)
        do {
            let req = try request("Users/\(storedUserId)/Items/\(itemId)")
            let jf = try await send(req, as: JellyfinItem.self)
            let refreshed = mediaItem(from: jf) ?? item
            let streams = jf.MediaSources?.first?.MediaStreams ?? []
            let audioTracks = streams.filter { $0.Type == "Audio" }.map { st in
                if let t = st.DisplayTitle, !t.isEmpty { return t }
                var parts: [String] = []
                if let lang = st.Language, !lang.isEmpty { parts.append(lang.uppercased()) }
                if let c = st.Codec { parts.append(c.uppercased()) }
                if let ch = st.Channels { parts.append(ch == 6 ? "5.1" : ch == 8 ? "7.1" : ch == 2 ? "2.0" : "\(ch)ch") }
                return parts.isEmpty ? "Audio" : parts.joined(separator: " · ")
            }
            let subtitleTracks = streams.filter { $0.Type == "Subtitle" }.map { st in
                if let t = st.DisplayTitle, !t.isEmpty { return t }
                var parts: [String] = []
                if let lang = st.Language, !lang.isEmpty { parts.append(lang.uppercased()) }
                if let c = st.Codec { parts.append(c.uppercased()) }
                return parts.isEmpty ? "Subtitle" : parts.joined(separator: " · ")
            }
            let people = jf.People ?? []
            var directors: [String] = []
            var writers: [String] = []
            var cast: [MediaDetails.CastMember] = []
            for p in people {
                guard let name = p.Name, !name.isEmpty else { continue }
                switch p.Type {
                case "Director":
                    directors.append(name)
                case "Writer":
                    writers.append(name)
                case "Actor", "GuestStar":
                    guard cast.count < 16 else { continue }
                    var thumb: URL?
                    if let pid = p.Id, p.PrimaryImageTag != nil {
                        thumb = makeURL(base: base, path: "Items/\(pid)/Images/Primary", query: [.init(name: "maxHeight", value: "240"), .init(name: "quality", value: "85")])
                    }
                    let cid = p.Id ?? "\(cast.count)-\(name)"
                    cast.append(MediaDetails.CastMember(id: cid, name: name, role: p.Role, thumbURL: thumb))
                default:
                    break
                }
            }
            let backdrop: URL?
            if jf.Type == "Episode", let sid = jf.SeriesId {
                backdrop = makeURL(base: base, path: "Items/\(sid)/Images/Backdrop/0", query: [.init(name: "maxWidth", value: "1280"), .init(name: "quality", value: "85")])
                    ?? backdropURL(for: jf, base: base)
            } else {
                backdrop = backdropURL(for: jf, base: base)
            }
            let aired = jf.PremiereDate.map { String($0.prefix(10)) }
            var versions: [MediaVersion] = []
            if let token = accessToken, let sources = jf.MediaSources, sources.count > 1 {
                for (idx, ms) in sources.enumerated() {
                    let msStreams = ms.MediaStreams ?? []
                    let video = msStreams.first { $0.Type == "Video" }
                    let audio = msStreams.first { $0.Type == "Audio" && ($0.IsDefault ?? false) } ?? msStreams.first { $0.Type == "Audio" }
                    let container = (ms.Container ?? jf.Container)?.lowercased()
                    let urls = streamURLs(itemId: jf.Id, mediaSourceId: ms.Id ?? jf.Id, container: container, base: base, token: token)
                    let vRange = video?.VideoRangeType ?? video?.VideoRange
                    let label = Self.versionLabel(
                        width: video?.Width, height: video?.Height,
                        videoCodec: video?.Codec, videoRange: vRange,
                        audioCodec: audio?.Codec, audioChannels: audio?.Channels,
                        container: container, fallbackName: ms.Name, index: idx
                    )
                    versions.append(MediaVersion(
                        id: ms.Id ?? "v-\(idx)",
                        label: label,
                        directURL: urls.direct,
                        avPlayerURL: urls.avPlayer,
                        container: container,
                        videoCodec: video?.Codec,
                        audioCodec: audio?.Codec,
                        audioChannels: audio?.Channels,
                        videoRange: vRange,
                        width: video?.Width,
                        height: video?.Height
                    ))
                }
            }
            return MediaDetails(
                item: refreshed,
                tagline: jf.Taglines?.first,
                contentRating: jf.OfficialRating,
                rating: jf.CommunityRating,
                year: jf.ProductionYear,
                airedDate: aired,
                studio: jf.Studios?.first?.Name,
                genres: jf.Genres ?? [],
                directors: directors,
                writers: writers,
                cast: cast,
                audioTracks: audioTracks,
                subtitleTracks: subtitleTracks,
                isWatched: jf.UserData?.Played ?? false,
                markers: await fetchedMarkers,
                backdropURL: backdrop,
                versions: versions
            )
        } catch {
            DiagLog.log("Jellyfin details failed for \(itemId): \(error.localizedDescription)", "jellyfin")
            return nil
        }
    }

    func markers(for item: MediaItem) async -> [MediaMarker] {
        guard isSignedIn, !demoMode, item.source == .jellyfin else { return [] }
        let itemId = String(item.id.dropFirst("jellyfin:".count))
        guard !itemId.isEmpty else { return [] }
        if let cached = markersCache[itemId] { return cached }

        var found: [MediaMarker] = []
        // 1) Jellyfin 10.9+ native MediaSegments API.
        if let req = try? request("MediaSegments/\(itemId)") {
            if let page = try? await send(req, as: JellyfinSegmentsPage.self) {
                found = (page.Items ?? []).compactMap { seg in
                    guard let s = seg.StartTicks, let e = seg.EndTicks, e > s else { return nil }
                    switch seg.Type?.lowercased() {
                    case "intro": return MediaMarker(kind: .intro, start: Double(s) / 10_000_000, end: Double(e) / 10_000_000)
                    case "outro", "credits": return MediaMarker(kind: .credits, start: Double(s) / 10_000_000, end: Double(e) / 10_000_000)
                    default: return nil
                    }
                }
            }
        }
        // 2) Fallback: Jellyfin Intro Skipper plugin API.
        if found.isEmpty, let req = try? request("Episode/\(itemId)/IntroSkipperSegments") {
            if let skip = try? await send(req, as: IntroSkipperResponse.self) {
                if let i = skip.Introduction, let s = i.IntroStart, let e = i.IntroEnd, e > s {
                    found.append(MediaMarker(kind: .intro, start: s, end: e))
                }
                if let c = skip.Credits, let s = c.IntroStart, let e = c.IntroEnd, e > s {
                    found.append(MediaMarker(kind: .credits, start: s, end: e))
                }
            }
        }
        markersCache[itemId] = found
        return found
    }

    /// Movies and series in this Jellyfin library featuring the given actor.
    func items(featuringActor name: String) async -> [MediaItem] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isSignedIn, !demoMode, !storedUserId.isEmpty else { return [] }
        do {
            let req = try request("Users/\(storedUserId)/Items", query: [
                .init(name: "Person", value: trimmed),
                .init(name: "Recursive", value: "true"),
                .init(name: "IncludeItemTypes", value: "Movie,Series"),
                .init(name: "Fields", value: Self.shelfFields),
                .init(name: "Limit", value: "50"),
            ])
            let page = try await send(req, as: ItemsPage.self)
            return page.Items.compactMap { $0.Type == "Series" ? showItem(from: $0) : mediaItem(from: $0) }.uniquedByID
        } catch {
            DiagLog.log("Jellyfin actor search failed for \(trimmed): \(error.localizedDescription)", "jellyfin")
            return []
        }
    }
}

// MARK: - Home rows

extension JellyfinClient {
    static let shelfSize = 24
    static let shelfKinds: [Shelf.Kind] = [.continueWatching, .upNext, .recentlyAddedMovies, .recentlyAddedShows,
                                           .recentlyReleasedMovies, .recentlyReleasedEpisodes, .recentlyWatched]

    /// Fill every Home row at once; a failing row is logged and left out.
    func loadShelves() async {
        guard isSignedIn, !demoMode else { return }
        shelfGeneration += 1
        let generation = shelfGeneration
        isLoadingShelves = true
        defer { if generation == shelfGeneration { isLoadingShelves = false } }
        var found: [Shelf.Kind: [MediaItem]] = [:]
        await withTaskGroup(of: (Shelf.Kind, [MediaItem]?).self) { group in
            for kind in Self.shelfKinds {
                group.addTask { @MainActor in
                    do { return (kind, try await self.shelfItems(kind, limit: Self.shelfSize)) } catch {
                        DiagLog.log("Jellyfin row \(kind.rawValue) failed: \(error.localizedDescription)", "jellyfin")
                        return (kind, nil)
                    }
                }
            }
            for await (kind, items) in group { if let items { found[kind] = items } }
        }
        guard generation == shelfGeneration else { return }
        // Next Up repeats what Continue Watching already shows (a half-watched episode).
        let continuing = Set((found[.continueWatching] ?? []).map(\.id))
        found[.upNext] = found[.upNext]?.filter { !continuing.contains($0.id) }
        shelves = Self.shelfKinds.compactMap { kind in
            guard let items = found[kind], !items.isEmpty else { return nil }
            return Shelf(kind: kind, items: items)
        }
    }

    /// The items of one row, newest first (`limit` 24 for the Home row, more for "See all").
    func shelfItems(_ kind: Shelf.Kind, limit: Int) async throws -> [MediaItem] {
        if demoMode { return shelves.first { $0.kind == kind }?.items ?? [] }
        let now = ISO8601DateFormatter().string(from: Date())
        let page: ItemsPage
        switch kind {
        case .continueWatching:
            page = try await query(types: "Movie,Episode", sort: "DatePlayed", limit: limit, extra: [.init(name: "Filters", value: "IsResumable")])
        case .upNext:
            let req = try request("Shows/NextUp", query: [
                .init(name: "userId", value: storedUserId),
                .init(name: "Limit", value: String(limit)),
                .init(name: "Fields", value: Self.shelfFields),
                .init(name: "EnableResumable", value: "false"),
                .init(name: "EnableRewatching", value: "false"),
            ])
            page = try await send(req, as: ItemsPage.self)
        case .recentlyAddedMovies:
            page = try await query(types: "Movie", sort: "DateCreated", limit: limit)
        case .recentlyAddedShows:
            page = try await query(types: "Series", sort: "DateLastContentAdded", limit: limit)
        case .recentlyReleasedMovies:
            page = try await query(types: "Movie", sort: "PremiereDate", limit: limit, extra: [.init(name: "MaxPremiereDate", value: now)])
        case .recentlyReleasedEpisodes:
            page = try await query(types: "Episode", sort: "PremiereDate", limit: limit, extra: [.init(name: "MaxPremiereDate", value: now)])
        case .recentlyWatched:
            page = try await query(types: "Movie,Episode", sort: "DatePlayed", limit: limit, extra: [.init(name: "Filters", value: "IsPlayed")])
        }
        return page.Items.compactMap { $0.Type == "Series" ? showItem(from: $0) : mediaItem(from: $0) }.uniquedByID
    }

    private func query(types: String, sort: String, limit: Int, extra: [URLQueryItem] = []) async throws -> ItemsPage {
        let req = try request("Users/\(storedUserId)/Items", query: [
            .init(name: "IncludeItemTypes", value: types),
            .init(name: "Recursive", value: "true"),
            .init(name: "SortBy", value: sort),
            .init(name: "SortOrder", value: "Descending"),
            .init(name: "Limit", value: String(limit)),
            .init(name: "Fields", value: Self.shelfFields),
            .init(name: "EnableTotalRecordCount", value: "false"),
        ] + extra)
        return try await send(req, as: ItemsPage.self)
    }
}

// MARK: - Wire models

struct JellyfinItem: Decodable, Sendable {
    let Id: String
    let Name: String
    let `Type`: String?
    let ProductionYear: Int?
    let Overview: String?
    let Container: String?
    let RunTimeTicks: Int64?
    let SeriesName: String?
    let SeriesId: String?
    let ChildCount: Int?
    let RecursiveItemCount: Int?
    let ParentIndexNumber: Int?
    let IndexNumber: Int?
    let Path: String?
    let Video3DFormat: String?
    let BackdropImageTags: [String]?
    let OfficialRating: String?
    let CommunityRating: Double?
    let PremiereDate: String?
    let DateCreated: String?
    let Taglines: [String]?
    let Genres: [String]?
    let Studios: [NamedTag]?
    let People: [Person]?
    let UserData: UserData?
    let MediaSources: [MediaSource]?

    struct NamedTag: Decodable, Sendable { let Name: String? }
    struct Person: Decodable, Sendable {
        let Id: String?
        let Name: String?
        let Role: String?
        let `Type`: String?
        let PrimaryImageTag: String?
    }

    struct UserData: Decodable, Sendable {
        let PlaybackPositionTicks: Int64?
        let Played: Bool?
    }

    struct MediaSource: Decodable, Sendable {
        let Id: String?
        let Name: String?
        let Container: String?
        let Path: String?
        let MediaStreams: [MediaStream]?
    }

    struct MediaStream: Decodable, Sendable {
        let `Type`: String?
        let Codec: String?
        let Channels: Int?
        let Language: String?
        let IsDefault: Bool?
        let VideoRange: String?
        let VideoRangeType: String?
        let Width: Int?
        let Height: Int?
        let CodecTag: String?
        let Index: Int?
        let IsExternal: Bool?
        let DisplayTitle: String?
    }
}

private struct JellyfinSegmentsPage: Decodable, Sendable {
    let Items: [Segment]?
    struct Segment: Decodable, Sendable {
        let `Type`: String?
        let StartTicks: Int64?
        let EndTicks: Int64?
    }
}

private struct IntroSkipperResponse: Decodable, Sendable {
    let Introduction: Seg?
    let Credits: Seg?
    struct Seg: Decodable, Sendable {
        let IntroStart: Double?
        let IntroEnd: Double?
    }
}

private struct ItemsPage: Decodable, Sendable { let Items: [JellyfinItem]; let TotalRecordCount: Int? }
private struct AuthResult: Decodable, Sendable {
    let AccessToken: String
    let User: User
    struct User: Decodable, Sendable { let Id: String; let Name: String? }
}

enum JellyfinError: LocalizedError {
    case noServer, badResponse, http(Int, String)
    var errorDescription: String? {
        switch self {
        case .noServer: return "Enter your Jellyfin server address first."
        case .badResponse: return "Unexpected response from server."
        case .http(let code, let body): return "HTTP \(code) \(body.prefix(200))"
        }
    }
}

struct AnyEncodable: Encodable {
    private let encodeFn: (Encoder) throws -> Void
    init(_ wrapped: Encodable) { encodeFn = wrapped.encode }
    func encode(to encoder: Encoder) throws { try encodeFn(encoder) }
}
