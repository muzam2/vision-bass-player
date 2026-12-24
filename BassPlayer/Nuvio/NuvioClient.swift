import Foundation
import Combine

// Nuvio inside Bass Player. Nuvio (github.com/tapframe/NuvioMobile, GPL-3.0) is a front end for
// Stremio addons; this is a Swift port of the part that matters here: install addons by their
// manifest link, browse their catalogues, search, open a film or series, collect streams from
// every addon and play one — through Bass Player's player, so the sub gets the bass.
//
// Protocol (public, the same for every addon):
//   <base>/manifest.json
//   <base>/catalog/<type>/<id>[/<extra>].json   extra = "search=…&skip=…"
//   <base>/meta/<type>/<id>.json
//   <base>/stream/<type>/<videoId>.json          videoId = "tt123" or "tt123:<season>:<episode>"
//
// Nuvio's own account sync lives on its private Supabase server (keys only in its release
// builds), so addons are added by link here, as in Nuvio's Settings → Addons.

/// One installed addon.
struct NuvioAddon: Identifiable, Codable, Equatable {
    var manifestURL: URL
    var id: String
    var name: String
    var version: String?
    var logo: URL?
    var description: String?
    var types: [String]
    /// Resource name → (types, id prefixes); nil types/prefixes = all.
    var resources: [Resource]
    var catalogs: [Catalog]
    var idPrefixes: [String]?

    struct Resource: Codable, Equatable {
        var name: String
        var types: [String]?
        var idPrefixes: [String]?
    }

    struct Catalog: Codable, Equatable, Identifiable {
        var type: String
        var id: String
        var name: String
        var supportsSearch: Bool
        /// Needs an extra (search, genre…) to return anything: not shown as a Home row.
        var requiresExtra: Bool
        var identity: String { "\(type)/\(id)" }
    }

    /// Everything before /manifest.json, without the query.
    var base: String {
        var s = manifestURL.absoluteString
        if let q = s.firstIndex(of: "?") { s = String(s[..<q]) }
        if s.hasSuffix("/manifest.json") { s.removeLast("/manifest.json".count) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func supports(_ resource: String, type: String, id: String) -> Bool {
        resources.contains { r in
            guard r.name == resource else { return false }
            let types = r.types ?? self.types
            if !types.isEmpty, !types.contains(type) { return false }
            if let prefixes = r.idPrefixes ?? idPrefixes, !prefixes.isEmpty {
                return prefixes.contains { id.hasPrefix($0) }
            }
            return true
        }
    }
}

/// A catalogue entry or a full meta.
struct NuvioMeta: Identifiable, Hashable {
    var id: String
    var type: String
    var name: String
    var poster: URL?
    var background: URL?
    var logo: URL?
    var description: String?
    var releaseInfo: String?
    var runtime: String?
    var genres: [String] = []
    var imdbRating: String?
    var videos: [NuvioVideo] = []

    var isSeries: Bool { type == "series" || (!videos.isEmpty && videos.contains { $0.season != nil }) }
    var seasons: [Int] {
        Array(Set(videos.compactMap(\.season))).sorted { a, b in (a == 0 ? Int.max : a) < (b == 0 ? Int.max : b) }
    }
}

struct NuvioVideo: Identifiable, Hashable {
    var id: String
    var title: String
    var season: Int?
    var episode: Int?
    var released: String?
    var thumbnail: URL?
    var overview: String?
}

struct NuvioStream: Identifiable, Hashable {
    let id = UUID()
    var addonID: String = ""
    var addonName: String
    var addonBase: String
    var name: String?
    var title: String?
    var url: URL?
    var infoHash: String?
    var externalURL: URL?
    var headers: [String: String]
    var filename: String?
    var bingeGroup: String?
    var subtitles: [URL]
    /// Stremio "sources" ("tracker:udp://…", "dht:…") and the file's index in the torrent.
    var sources: [String] = []
    var fileIdx: Int?

    /// A direct link (debrid can turn a torrent into one: `NuvioClient.canPlay`).
    var isPlayable: Bool { url != nil }
    var isTorrent: Bool { url == nil && infoHash != nil }
    var trackers: [String] { sources.filter { $0.hasPrefix("tracker:") }.map { String($0.dropFirst("tracker:".count)) } }

    /// First line: the addon's label (often quality / provider).
    var headline: String { (name ?? addonName).replacingOccurrences(of: "\n", with: " ") }
    /// The rest (file name, size, seeders…), as the addon wrote it.
    var detail: String? { title ?? filename }

    static func == (a: NuvioStream, b: NuvioStream) -> Bool { a.id == b.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct NuvioStreamGroup: Identifiable {
    var id: String { addonBase }
    var addonName: String
    var addonBase: String
    var streams: [NuvioStream]
    var error: String?
}

struct NuvioRow: Identifiable {
    var id: String { "\(addonID)/\(catalog.identity)" }
    var addonID: String
    var addonName: String
    var catalog: NuvioAddon.Catalog
    var items: [NuvioMeta]
    /// Search results: the catalogue's own name ("Popular") would mislead.
    var isSearch = false
    var title: String {
        let kind = catalog.type == "movie" ? "Films" : catalog.type == "series" ? "Series" : catalog.type.capitalized
        return isSearch ? kind : "\(catalog.name) · \(kind)"
    }
}

/// Navigation value for a title (type + id is what the meta endpoint needs).
struct NuvioRef: Hashable {
    var type: String
    var id: String
    var name: String
    var poster: URL?
}

@MainActor
final class NuvioClient: ObservableObject {
    /// Stremio's public catalogue/metadata addon (no streams): Home rows and title pages work
    /// before any stream addon is added.
    static let cinemeta = URL(string: "https://v3-cinemeta.strem.io/manifest.json")!

    @Published private(set) var addons: [NuvioAddon] = []
    @Published private(set) var rows: [NuvioRow] = []
    @Published private(set) var isBusy = false
    @Published private(set) var isLoadingRows = false
    @Published var errorMessage: String?
    /// Debrid service for torrent results (Addons → Debrid).
    let debrid = DebridSettings()

    private let defaults = UserDefaults.standard
    private static let addonsKey = "nuvio.addons"
    private var cancellables = Set<AnyCancellable>()
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 15
        c.httpAdditionalHeaders = ["User-Agent": "BassPlayer/0.2 (Stremio addon client)"]
        return URLSession(configuration: c)
    }()
    private var rowsLoadedAt: Date?
    private var rowsGeneration = 0
    private var metaCache: [String: NuvioMeta] = [:]

    init() {
        var hadSaved = false
        if let raw = Keychain.get(Self.addonsKey) {
            hadSaved = true
            if let data = raw.data(using: .utf8),
               let saved = try? JSONDecoder().decode([NuvioAddon].self, from: data) {
                addons = saved
            }
        } else if let data = defaults.data(forKey: Self.addonsKey) {
            hadSaved = true
            if let saved = try? JSONDecoder().decode([NuvioAddon].self, from: data) {
                addons = saved
            }
            if let raw = String(data: data, encoding: .utf8) {
                Keychain.set(raw, for: Self.addonsKey)
            }
            defaults.removeObject(forKey: Self.addonsKey)
        }
        debrid.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        if addons.isEmpty, !hadSaved {
            Task { try? await self.install(Self.cinemeta.absoluteString) }
        }
    }

    var hasStreamAddon: Bool { addons.contains { a in a.resources.contains { $0.name == "stream" } } }

    /// Direct links always; torrents once a debrid service is set up.
    func canPlay(_ s: NuvioStream) -> Bool { s.isPlayable || (s.isTorrent && debrid.isConfigured) }

    /// The player item for a stream, asking the debrid service for a link first if it's a torrent,
    /// and attaching subtitles from any installed Stremio subtitle addons.
    func prepareItem(meta: NuvioMeta, video: NuvioVideo?, stream: NuvioStream, preferredSubtitleLanguage: String? = nil) async throws -> MediaItem {
        metaCache[meta.id] = meta
        async let addonSubtitles = fetchSubtitles(type: meta.type, id: meta.id, videoId: video?.id, preferredLanguage: preferredSubtitleLanguage)
        var s = stream
        if s.url == nil {
            guard let hash = s.infoHash else { throw DebridError.failed("This stream can't play in Bass Player.") }
            guard debrid.isConfigured, let provider = debrid.provider else { throw DebridError.notConfigured }
            let r = try await DebridResolver.resolve(
                .init(infoHash: hash, trackers: s.trackers, fileIdx: s.fileIdx, filename: s.filename,
                      season: video?.season, episode: video?.episode),
                provider: provider, apiKey: debrid.apiKey)
            s.url = r.url
            s.filename = r.filename ?? s.filename
            DiagLog.log("debrid: \(provider.label) gave a link for \(meta.name)", "nuvio")
        }
        let fetchedSubs = await addonSubtitles
        if !fetchedSubs.isEmpty {
            s.subtitles = Self.mergeURLs(s.subtitles, fetchedSubs)
        }
        return item(for: meta, video: video, stream: s)
    }

    // MARK: - Addons

    /// Accepts https:// and stremio:// links, with or without /manifest.json.
    @discardableResult
    func install(_ link: String) async throws -> NuvioAddon {
        var s = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("stremio://") { s = "https://" + s.dropFirst("stremio://".count) }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard var url = URL(string: s) else { throw NuvioError.badLink }
        if !url.path.hasSuffix("manifest.json") {
            let noQuery = s.split(separator: "?", maxSplits: 1).first.map(String.init) ?? s
            guard let u = URL(string: noQuery.hasSuffix("/") ? noQuery + "manifest.json" : noQuery + "/manifest.json") else {
                throw NuvioError.badLink
            }
            url = u
        }
        isBusy = true
        defer { isBusy = false }
        let json = try await fetchJSON(url)
        guard let addon = Self.parseManifest(json, url: url) else { throw NuvioError.notAnAddon }
        addons.removeAll { $0.id == addon.id || $0.manifestURL == addon.manifestURL }
        addons.append(addon)
        save()
        DiagLog.log("addon installed: \(addon.name) (\(addon.resources.map(\.name).joined(separator: ",")))", "nuvio")
        rowsLoadedAt = nil
        await loadRows()
        return addon
    }

    func remove(_ addon: NuvioAddon) {
        addons.removeAll { $0.id == addon.id }
        save()
        rows.removeAll { $0.addonID == addon.id }
    }

    func move(from: IndexSet, to: Int) {
        addons.move(fromOffsets: from, toOffset: to)
        save()
        rowsLoadedAt = nil
        Task { await loadRows() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(addons),
           let raw = String(data: data, encoding: .utf8) {
            Keychain.set(raw, for: Self.addonsKey)
            defaults.removeObject(forKey: Self.addonsKey)
        }
    }

    // MARK: - Home rows

    /// Runs in a task of its own: tvOS cancels a tab's `.task` while the tab is still on screen, and
    /// a load that died with it left the page empty.
    func loadRows(ifOlderThan age: TimeInterval = 0) async {
        if age > 0 {
            if isLoadingRows { return }
            if let t = rowsLoadedAt, Date().timeIntervalSince(t) < age, !rows.isEmpty { return }
        }
        await Task { await fetchRows() }.value
    }

    private func fetchRows() async {
        rowsGeneration += 1
        let generation = rowsGeneration
        isLoadingRows = true
        defer { if generation == rowsGeneration { isLoadingRows = false } }
        let wanted: [(NuvioAddon, NuvioAddon.Catalog)] = addons.flatMap { a in
            a.resources.contains { $0.name == "catalog" } ? a.catalogs.filter { !$0.requiresExtra }.map { (a, $0) } : []
        }.prefix(16).map { $0 }
        var result: [Int: NuvioRow] = [:]
        await withTaskGroup(of: (Int, NuvioRow?).self) { group in
            for (i, pair) in wanted.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (i, nil) }
                    let items = (try? await self.catalog(pair.0, pair.1, extra: nil)) ?? []
                    guard !items.isEmpty else { return (i, nil) }
                    return (i, NuvioRow(addonID: pair.0.id, addonName: pair.0.name, catalog: pair.1, items: items))
                }
            }
            for await (i, row) in group { if let row { result[i] = row } }
        }
        guard generation == rowsGeneration else { return }
        rows = result.keys.sorted().compactMap { result[$0] }
        rowsLoadedAt = rows.isEmpty ? nil : Date()
        errorMessage = rows.isEmpty && !addons.isEmpty ? "No catalogue answered. Check the addons." : nil
    }

    func catalog(_ addon: NuvioAddon, _ catalog: NuvioAddon.Catalog, extra: String?) async throws -> [NuvioMeta] {
        var path = "\(addon.base)/catalog/\(Self.enc(catalog.type))/\(Self.enc(catalog.id))"
        if let extra { path += "/\(extra)" }
        guard let url = URL(string: path + ".json") else { return [] }
        let json = try await fetchJSON(url)
        var seen = Set<String>()
        return ((json["metas"] as? [[String: Any]]) ?? [])
            .compactMap { Self.parseMeta($0, fallbackType: catalog.type) }
            .filter { seen.insert($0.id).inserted }
    }

    // MARK: - Search

    func search(_ query: String) async -> [NuvioRow] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let wanted: [(NuvioAddon, NuvioAddon.Catalog)] = addons.flatMap { a in
            a.catalogs.filter(\.supportsSearch).map { (a, $0) }
        }
        var result: [Int: NuvioRow] = [:]
        await withTaskGroup(of: (Int, NuvioRow?).self) { group in
            for (i, pair) in wanted.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (i, nil) }
                    let items = (try? await self.catalog(pair.0, pair.1, extra: "search=\(Self.enc(q))")) ?? []
                    return (i, items.isEmpty ? nil : NuvioRow(addonID: pair.0.id, addonName: pair.0.name, catalog: pair.1, items: items, isSearch: true))
                }
            }
            for await (i, row) in group { if let row { result[i] = row } }
        }
        return result.keys.sorted().compactMap { result[$0] }
    }

    // MARK: - Meta

    func meta(_ ref: NuvioRef) async throws -> NuvioMeta {
        let candidates = addons.filter { $0.supports("meta", type: ref.type, id: ref.id) }
        var lastError: Error = NuvioError.noMetaAddon
        for addon in candidates {
            do {
                guard let url = URL(string: "\(addon.base)/meta/\(Self.enc(ref.type))/\(Self.enc(ref.id)).json") else { continue }
                let json = try await fetchJSON(url)
                if let m = json["meta"] as? [String: Any], let meta = Self.parseMeta(m, fallbackType: ref.type) {
                    metaCache[meta.id] = meta
                    return meta
                }
            } catch { lastError = error }
        }
        throw lastError
    }

    // MARK: - Streams

    /// Every stream addon asked at once; groups in addon order, as they answer.
    func streams(type: String, videoId: String) async -> [NuvioStreamGroup] {
        let candidates = addons.filter { $0.supports("stream", type: type, id: videoId) }
        var result: [Int: NuvioStreamGroup] = [:]
        await withTaskGroup(of: (Int, NuvioStreamGroup).self) { group in
            for (i, addon) in candidates.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (i, NuvioStreamGroup(addonName: addon.name, addonBase: addon.base, streams: [])) }
                    do {
                        return (i, NuvioStreamGroup(addonName: addon.name, addonBase: addon.base,
                                                    streams: try await self.streams(addon, type: type, videoId: videoId)))
                    } catch {
                        return (i, NuvioStreamGroup(addonName: addon.name, addonBase: addon.base, streams: [],
                                                    error: error.localizedDescription))
                    }
                }
            }
            for await (i, g) in group { result[i] = g }
        }
        return result.keys.sorted().compactMap { result[$0] }
    }

    private func streams(_ addon: NuvioAddon, type: String, videoId: String) async throws -> [NuvioStream] {
        guard let url = URL(string: "\(addon.base)/stream/\(Self.enc(type))/\(Self.enc(videoId)).json") else { return [] }
        let json = try await fetchJSON(url, timeout: 30)
        return ((json["streams"] as? [[String: Any]]) ?? []).map { Self.parseStream($0, addon: addon) }
    }

    // MARK: - Subtitle addons

    /// Query every installed addon supporting the `subtitles` resource, prioritizing the user's
    /// preferred language and returning deduplicated HTTP(S) subtitle URLs.
    func fetchSubtitles(type: String, id: String, videoId: String?, preferredLanguage: String? = nil) async -> [URL] {
        let targetId = videoId ?? id
        let candidates = addons.filter { $0.supports("subtitles", type: type, id: targetId) }
        guard !candidates.isEmpty else { return [] }
        let prefLang = (preferredLanguage ?? defaults.string(forKey: "player.prefSubLang") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        struct SubEntry: Sendable {
            let url: URL
            let lang: String
        }

        var collected: [Int: [SubEntry]] = [:]
        await withTaskGroup(of: (Int, [SubEntry]).self) { group in
            for (i, addon) in candidates.enumerated() {
                group.addTask { [weak self] in
                    guard let self,
                          let url = URL(string: "\(addon.base)/subtitles/\(Self.enc(type))/\(Self.enc(targetId)).json") else {
                        return (i, [])
                    }
                    guard let json = try? await self.fetchJSON(url, timeout: 8) else { return (i, []) }
                    let rawList = json["subtitles"] as? [[String: Any]] ?? []
                    let parsed: [SubEntry] = rawList.compactMap { entry in
                        guard let rawURL = entry["url"] as? String,
                              let subURL = URL(string: rawURL),
                              let scheme = subURL.scheme?.lowercased(),
                              scheme == "http" || scheme == "https" else { return nil }
                        let lang = (entry["lang"] as? String ?? "").lowercased()
                        return SubEntry(url: subURL, lang: lang)
                    }
                    return (i, parsed)
                }
            }
            for await (i, list) in group { collected[i] = list }
        }

        let ordered = collected.keys.sorted().flatMap { collected[$0] ?? [] }
        var preferred: [URL] = []
        var others: [URL] = []
        for entry in ordered {
            if !prefLang.isEmpty, Self.languageMatches(entry.lang, preferred: prefLang) {
                preferred.append(entry.url)
            } else {
                others.append(entry.url)
            }
        }
        return Self.mergeURLs(preferred, others)
    }

    nonisolated private static func mergeURLs(_ first: [URL], _ second: [URL]) -> [URL] {
        var seen = Set<String>()
        var out: [URL] = []
        for u in first + second {
            if seen.insert(u.absoluteString).inserted { out.append(u) }
        }
        return out
    }

    nonisolated private static func languageMatches(_ candidate: String, preferred: String) -> Bool {
        let c = candidate.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let p = preferred.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !c.isEmpty, !p.isEmpty else { return false }
        if c == p || c.hasPrefix(p + "-") || c.hasPrefix(p + "_") { return true }
        let aliases: [String: Set<String>] = [
            "en": ["en", "eng", "english"],
            "es": ["es", "spa", "spanish"],
            "fr": ["fr", "fre", "fra", "french"],
            "de": ["de", "ger", "deu", "german"],
            "it": ["it", "ita", "italian"],
            "pt": ["pt", "por", "portuguese", "pob"],
            "ja": ["ja", "jpn", "japanese"],
            "ko": ["ko", "kor", "korean"],
            "zh": ["zh", "chi", "zho", "chinese"],
            "ru": ["ru", "rus", "russian"],
            "ar": ["ar", "ara", "arabic"],
            "hi": ["hi", "hin", "hindi"],
            "nl": ["nl", "dut", "nld", "dutch"],
            "pl": ["pl", "pol", "polish"],
            "sv": ["sv", "swe", "swedish"],
            "tr": ["tr", "tur", "turkish"],
        ]
        if let group = aliases[p] ?? aliases.values.first(where: { $0.contains(p) }) {
            let base = c.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? c
            return group.contains(c) || group.contains(base)
        }
        return false
    }

    nonisolated private static func baseMetaId(from videoId: String) -> String {
        let parts = videoId.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 3, Int(parts[parts.count - 1]) != nil, Int(parts[parts.count - 2]) != nil {
            return parts.dropLast(2).joined(separator: ":")
        }
        return videoId
    }

    // MARK: - Next episode (bingeGroup autoplay)

    /// Resolve the next episode in a Nuvio series, preferring the same `bingeGroup` stream.
    func resolveNextEpisode(after item: MediaItem, preferredSubtitleLanguage: String? = nil) async -> MediaItem? {
        guard item.source == .nuvio, let ref = item.nuvioStream else { return nil }
        let metaId = Self.baseMetaId(from: ref.videoId)
        let resolvedMeta: NuvioMeta?
        if let cached = metaCache[metaId] {
            resolvedMeta = cached
        } else {
            resolvedMeta = try? await meta(NuvioRef(type: ref.type, id: metaId, name: item.showTitle ?? item.title, poster: item.posterURL))
        }
        guard let meta = resolvedMeta, !meta.videos.isEmpty else { return nil }

        let ordered = meta.videos
            .filter { $0.season != nil && $0.episode != nil }
            .sorted { a, b in
                let sa = (a.season ?? 0) == 0 ? Int.max : (a.season ?? 0)
                let sb = (b.season ?? 0) == 0 ? Int.max : (b.season ?? 0)
                if sa != sb { return sa < sb }
                return (a.episode ?? 0) < (b.episode ?? 0)
            }
        let currentIndex = ordered.firstIndex(where: { $0.id == ref.videoId })
            ?? ordered.firstIndex(where: { $0.season == item.season && $0.episode == item.episodeNumber })
        guard let idx = currentIndex, idx + 1 < ordered.count else { return nil }
        let nextVideo = ordered[idx + 1]

        let groups = await streams(type: meta.type, videoId: nextVideo.id)
        let playable = groups.flatMap(\.streams).filter { canPlay($0) }
        guard !playable.isEmpty else { return nil }

        let chosen: NuvioStream
        if let bg = ref.bingeGroup, !bg.isEmpty,
           let match = playable.first(where: { $0.bingeGroup == bg && $0.isPlayable })
                ?? playable.first(where: { $0.bingeGroup == bg }) {
            chosen = match
        } else if let directSameAddon = playable.first(where: {
            $0.isPlayable && ((ref.addonID != nil && $0.addonID == ref.addonID) || (!ref.addonBase.isEmpty && $0.addonBase == ref.addonBase))
        }) {
            chosen = directSameAddon
        } else if let direct = playable.first(where: \.isPlayable) {
            chosen = direct
        } else {
            chosen = playable[0]
        }

        return try? await prepareItem(meta: meta, video: nextVideo, stream: chosen, preferredSubtitleLanguage: preferredSubtitleLanguage)
    }

    // MARK: - Playing

    private static func userAgent(in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare("User-Agent") == .orderedSame }?.value
    }

    nonisolated static func parseRuntimeMinutes(_ raw: String?) -> Int? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        if let plain = Int(raw), plain > 0 { return plain }
        var total = 0
        var matched = false
        if let reH = try? NSRegularExpression(pattern: #"(\d+)\s*h"#),
           let m = reH.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let r = Range(m.range(at: 1), in: raw), let h = Int(raw[r]) {
            total += h * 60
            matched = true
        }
        if let reM = try? NSRegularExpression(pattern: #"(\d+)\s*m(?:in)?"#),
           let m = reM.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let r = Range(m.range(at: 1), in: raw), let mins = Int(raw[r]) {
            total += mins
            matched = true
        }
        if matched, total > 0 { return total }
        if let reN = try? NSRegularExpression(pattern: #"(\d+)"#),
           let m = reN.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
           let r = Range(m.range(at: 1), in: raw), let n = Int(raw[r]), n > 0 {
            return n
        }
        return nil
    }

    /// The player item for a stream. Its id is the title (and episode), not the link, so resume
    /// and Continue Watching follow the film whichever stream plays it.
    func item(for meta: NuvioMeta, video: NuvioVideo?, stream: NuvioStream) -> MediaItem {
        let videoId = video?.id ?? meta.id
        var title = meta.name
        var subtitle = meta.releaseInfo ?? (meta.isSeries ? "Series" : "Film")
        if let v = video, let s = v.season, let e = v.episode {
            title = "\(meta.name) · S\(String(format: "%02d", s))E\(String(format: "%02d", e))"
            subtitle = v.title
        }
        let ext = stream.url.map { ($0.path as NSString).pathExtension.lowercased() } ?? ""
        let name = stream.filename ?? stream.url?.lastPathComponent ?? title
        var item = MediaItem(
            id: "nuvio:\(meta.type):\(videoId)", source: .nuvio, title: title, subtitle: subtitle,
            overview: video?.overview ?? meta.description,
            runtimeMinutes: Self.parseRuntimeMinutes(meta.runtime),
            posterURL: meta.poster,
            directURL: stream.url, avPlayerURL: stream.url,
            container: ext.isEmpty ? nil : ext, videoCodec: nil, audioCodec: nil, audioChannels: nil, videoRange: nil,
            isEpisode: video?.season != nil, width: nil, height: nil,
            stereo: StereoFormat.detect(name: name, path: stream.url?.path ?? "", width: nil, height: nil, codecTag: nil),
            needsResolve: false, youtubeId: nil, userAgent: Self.userAgent(in: stream.headers)
        )
        item.subtitleURLs = stream.subtitles
        item.artURL = video?.thumbnail ?? meta.background
        item.showTitle = video != nil ? meta.name : nil
        item.season = video?.season
        item.episodeNumber = video?.episode
        item.httpHeaders = stream.headers.isEmpty ? nil : stream.headers
        let storedAddonID = stream.addonID.isEmpty ? nil : stream.addonID
        item.nuvioStream = NuvioStreamRef(
            type: meta.type, videoId: videoId,
            addonBase: storedAddonID == nil ? stream.addonBase : "",
            bingeGroup: stream.bingeGroup, filename: stream.filename,
            infoHash: stream.infoHash, fileIdx: stream.fileIdx,
            resolvedAt: stream.url != nil ? Date() : nil,
            trackers: stream.trackers.isEmpty ? nil : stream.trackers,
            addonID: storedAddonID
        )
        return item
    }

    /// Debrid and similar links expire: before playing from Continue Watching, ask the same
    /// addon again and take the same release (binge group, else file name), else the first link.
    /// Recently resolved items (< 5 min) skip re-resolution to avoid duplicate debrid calls.
    func resolve(_ item: MediaItem, preferredSubtitleLanguage: String? = nil) async throws -> MediaItem {
        if item.directURL != nil, let t = item.nuvioStream?.resolvedAt, Date().timeIntervalSince(t) < 300 {
            return item
        }
        if let ref = item.nuvioStream, let hash = ref.infoHash, debrid.isConfigured, let provider = debrid.provider {
            async let addonSubtitles = fetchSubtitles(type: ref.type, id: Self.baseMetaId(from: ref.videoId), videoId: ref.videoId, preferredLanguage: preferredSubtitleLanguage)
            let r = try await DebridResolver.resolve(
                .init(infoHash: hash, trackers: ref.trackers ?? [], fileIdx: ref.fileIdx, filename: ref.filename,
                      season: item.season, episode: item.episodeNumber),
                provider: provider, apiKey: debrid.apiKey)
            var out = item
            out.directURL = r.url
            out.avPlayerURL = r.url
            out.nuvioStream?.resolvedAt = Date()
            let fetchedSubs = await addonSubtitles
            if !fetchedSubs.isEmpty { out.subtitleURLs = Self.mergeURLs(out.subtitleURLs, fetchedSubs) }
            DiagLog.log("re-resolved \(item.title) via \(provider.label)", "nuvio")
            return out
        }
        guard let ref = item.nuvioStream else { return item }
        // A torrent without a debrid service: only good if the addon itself has a link for it.
        let isTorrent = ref.infoHash != nil
        async let addonSubtitles = fetchSubtitles(type: ref.type, id: Self.baseMetaId(from: ref.videoId), videoId: ref.videoId, preferredLanguage: preferredSubtitleLanguage)
        let addon = ref.addonID.flatMap { id in addons.first { $0.id == id } }
            ?? (!ref.addonBase.isEmpty ? addons.first { $0.base == ref.addonBase } : nil)
        guard let addon,
              let fresh = try? await streams(addon, type: ref.type, videoId: ref.videoId).filter(\.isPlayable),
              !fresh.isEmpty else {
            if isTorrent { throw DebridError.notConfigured }
            var out = item
            let fetchedSubs = await addonSubtitles
            if !fetchedSubs.isEmpty { out.subtitleURLs = Self.mergeURLs(out.subtitleURLs, fetchedSubs) }
            return out
        }
        let same = fresh.first { ref.bingeGroup != nil && $0.bingeGroup == ref.bingeGroup }
            ?? fresh.first { ref.filename != nil && $0.filename == ref.filename }
        if same == nil, isTorrent { throw DebridError.notConfigured }
        let pick = same ?? fresh[0]
        var out = item
        out.directURL = pick.url
        out.avPlayerURL = pick.url
        out.httpHeaders = pick.headers.isEmpty ? nil : pick.headers
        out.userAgent = Self.userAgent(in: pick.headers)
        out.nuvioStream?.resolvedAt = Date()
        let fetchedSubs = await addonSubtitles
        let mergedSubs = Self.mergeURLs(pick.subtitles.isEmpty ? out.subtitleURLs : pick.subtitles, fetchedSubs)
        if !mergedSubs.isEmpty { out.subtitleURLs = mergedSubs }
        DiagLog.log("re-resolved \(item.title) via \(addon.name)", "nuvio")
        return out
    }

    // MARK: - HTTP / parsing

    private func fetchJSON(_ url: URL, timeout: TimeInterval = 15) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NuvioError.http(http.statusCode)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NuvioError.notJSON }
        return json
    }

    /// encodeURIComponent, as Stremio clients do.
    nonisolated static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    nonisolated static func parseManifest(_ j: [String: Any], url: URL) -> NuvioAddon? {
        guard let id = j["id"] as? String, let name = j["name"] as? String else { return nil }
        let types = j["types"] as? [String] ?? []
        let prefixes = j["idPrefixes"] as? [String]
        var resources: [NuvioAddon.Resource] = []
        for r in j["resources"] as? [Any] ?? [] {
            if let s = r as? String {
                resources.append(.init(name: s, types: nil, idPrefixes: nil))
            } else if let o = r as? [String: Any], let n = o["name"] as? String {
                resources.append(.init(name: n, types: o["types"] as? [String], idPrefixes: o["idPrefixes"] as? [String]))
            }
        }
        let catalogs: [NuvioAddon.Catalog] = (j["catalogs"] as? [[String: Any]] ?? []).compactMap { c in
            guard let type = c["type"] as? String, let cid = c["id"] as? String else { return nil }
            let extras = c["extra"] as? [[String: Any]] ?? []
            let names = extras.compactMap { $0["name"] as? String }
            let required = extras.contains { ($0["isRequired"] as? Bool) == true }
                || (c["extraRequired"] as? [String])?.isEmpty == false
            let search = names.contains("search") || (c["extraSupported"] as? [String])?.contains("search") == true
            return .init(type: type, id: cid, name: (c["name"] as? String) ?? cid, supportsSearch: search, requiresExtra: required)
        }
        return NuvioAddon(manifestURL: url, id: id, name: name, version: j["version"] as? String,
                          logo: (j["logo"] as? String).flatMap(URL.init(string:)), description: j["description"] as? String,
                          types: types, resources: resources, catalogs: catalogs, idPrefixes: prefixes)
    }

    nonisolated static func parseMeta(_ m: [String: Any], fallbackType: String) -> NuvioMeta? {
        guard let id = m["id"] as? String ?? m["imdb_id"] as? String, let name = m["name"] as? String else { return nil }
        func url(_ k: String) -> URL? { (m[k] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) } }
        let videos: [NuvioVideo] = (m["videos"] as? [[String: Any]] ?? []).compactMap { v in
            guard let vid = v["id"] as? String else { return nil }
            return NuvioVideo(id: vid, title: (v["title"] as? String) ?? (v["name"] as? String) ?? vid,
                              season: (v["season"] as? Int) ?? (v["season"] as? NSNumber)?.intValue,
                              episode: (v["episode"] as? Int) ?? (v["number"] as? Int),
                              released: v["released"] as? String,
                              thumbnail: (v["thumbnail"] as? String).flatMap(URL.init(string:)),
                              overview: (v["overview"] as? String) ?? (v["description"] as? String))
        }
        var rating = m["imdbRating"] as? String
        if rating == nil, let n = m["imdbRating"] as? NSNumber { rating = n.stringValue }
        if rating?.trimmingCharacters(in: .whitespaces).isEmpty == true { rating = nil }   // Cinemeta sends ""
        let releaseInfo = (m["releaseInfo"] as? String)
            ?? (m["year"] as? String)
            ?? (m["year"] as? NSNumber)?.stringValue
        let runtime = (m["runtime"] as? String)
            ?? (m["runtime"] as? NSNumber).map { "\($0.intValue) min" }
        return NuvioMeta(id: id, type: (m["type"] as? String) ?? fallbackType, name: name,
                         poster: url("poster"), background: url("background"), logo: url("logo"),
                         description: (m["description"] as? String) ?? (m["overview"] as? String),
                         releaseInfo: releaseInfo,
                         runtime: runtime, genres: (m["genres"] as? [String]) ?? (m["genre"] as? [String]) ?? [],
                         imdbRating: rating, videos: videos)
    }

    nonisolated static func parseStream(_ s: [String: Any], addon: NuvioAddon) -> NuvioStream {
        let hints = s["behaviorHints"] as? [String: Any] ?? [:]
        let proxy = hints["proxyHeaders"] as? [String: Any]
        let headers = (proxy?["request"] as? [String: String]) ?? [:]
        let subs = (s["subtitles"] as? [[String: Any]] ?? []).compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
        let link = (s["url"] as? String).flatMap { u -> URL? in
            guard let url = URL(string: u), let scheme = url.scheme?.lowercased(),
                  ["http", "https", "ftp", "rtmp", "rtsp"].contains(scheme) else { return nil }
            return url
        }
        return NuvioStream(addonID: addon.id, addonName: addon.name, addonBase: addon.base,
                           name: s["name"] as? String,
                           title: (s["title"] as? String) ?? (s["description"] as? String),
                           url: link, infoHash: s["infoHash"] as? String,
                           externalURL: (s["externalUrl"] as? String).flatMap(URL.init(string:)),
                           headers: headers, filename: hints["filename"] as? String,
                           bingeGroup: hints["bingeGroup"] as? String, subtitles: subs,
                           sources: s["sources"] as? [String] ?? [], fileIdx: s["fileIdx"] as? Int)
    }
}

/// Enough to fetch the same release again later (`NuvioClient.resolve`).
struct NuvioStreamRef: Codable, Hashable {
    var type: String
    var videoId: String
    var addonBase: String
    var bingeGroup: String?
    var filename: String?
    /// Debrid-played torrents: asked of the debrid service again rather than the addon.
    var infoHash: String? = nil
    var fileIdx: Int? = nil
    var resolvedAt: Date? = nil
    var trackers: [String]? = nil
    var addonID: String? = nil
}

enum NuvioError: LocalizedError {
    case badLink, notAnAddon, notJSON, noMetaAddon, http(Int)
    var errorDescription: String? {
        switch self {
        case .badLink: return "That doesn't look like an addon link."
        case .notAnAddon: return "That link isn't a Stremio addon manifest."
        case .notJSON: return "The addon answered with something other than JSON."
        case .noMetaAddon: return "No addon describes this title."
        case .http(let c): return "The addon answered HTTP \(c)."
        }
    }
}
