import Foundation

/// Which media server an item came from.
enum MediaSource: String, CaseIterable, Identifiable, Codable {
    case jellyfin, plex, youtube, nas, nuvio
    var id: String { rawValue }
    var label: String {
        switch self {
        case .jellyfin: return "Jellyfin"
        case .plex: return "Plex"
        case .youtube: return "YouTube"
        case .nas: return "NAS"
        case .nuvio: return "Nuvio"
        }
    }
}

/// Server-agnostic description of something playable. Both clients map into this so the
/// library UI, the player and the bass pipeline never care where a file lives.
struct MediaItem: Identifiable, Hashable, Codable {
    let id: String                 // "<source>:<server item id>"
    let source: MediaSource
    let title: String
    let subtitle: String?          // year, or "Show · S01E02"
    let overview: String?
    let runtimeMinutes: Int?
    let posterURL: URL?
    /// Direct-play URL of the original file (FFmpeg backend).
    var directURL: URL?
    /// URL that AVPlayer can handle (may be a server-side remux/transcode). Falls back to directURL.
    var avPlayerURL: URL?
    var container: String?
    var videoCodec: String?
    var audioCodec: String?
    var audioChannels: Int?
    var videoRange: String?        // "SDR", "HDR10", "HLG", "Dolby Vision"...
    let isEpisode: Bool
    var width: Int?
    var height: Int?
    /// Detected 3D packing (nil = 2D as far as we can tell). User overrides live in LibraryStore.
    var stereo: StereoFormat?
    /// Stream URLs must be fetched just before playback (YouTube links expire after ~6 h).
    var needsResolve = false
    /// YouTube video id, when this item came from YouTube (drives resolution + SponsorBlock).
    var youtubeId: String? = nil
    /// User-Agent the stream URLs were issued for; the player must send the same one.
    var userAgent: String? = nil
    /// Detected VR projection (nil = flat). User overrides live in LibraryStore.
    var projection: ScreenProjection? = nil
    /// External subtitle files (SRT/ASS/VTT) offered by the server.
    var subtitleURLs: [URL] = []
    /// Server-side resume position in seconds, if the server knows one.
    var serverResumeSeconds: Double? = nil
    /// Set on a TV series (not playable): the server key whose episodes are fetched on demand.
    var showKey: String? = nil
    /// Episodes: the series' server key, season and episode numbers.
    var parentShowKey: String? = nil
    var season: Int? = nil
    var episodeNumber: Int? = nil
    /// 16:9 artwork: an episode's still, a film's or series' backdrop (Continue Watching cards,
    /// episode lists). Episodes keep the series poster in `posterURL`.
    var artURL: URL? = nil
    /// Episodes: the series name (card title in poster rows).
    var showTitle: String? = nil
    /// Request headers the stream needs (Stremio addons' proxyHeaders). Optional so older saved
    /// items still decode.
    var httpHeaders: [String: String]? = nil
    /// Nuvio: which addon and release this came from, to fetch a fresh link later.
    var nuvioStream: NuvioStreamRef? = nil
    /// Release year, for sorting and metadata display.
    var year: Int? = nil
    /// Unix timestamp (seconds) when the item was added to the library, for Date Added sorting.
    var addedAt: Int? = nil
    /// Community / audience rating (0...10).
    var rating: Double? = nil
    /// Genre names for library filtering.
    var genres: [String]? = nil
    /// Server-known watched state (nil if unknown).
    var isWatched: Bool? = nil

    var isShow: Bool { showKey != nil }

    /// Returns a copy with a chosen `MediaVersion`'s stream URLs and technical metadata applied.
    func applying(version v: MediaVersion) -> MediaItem {
        var copy = self
        if let u = v.directURL { copy.directURL = u }
        if let u = v.avPlayerURL { copy.avPlayerURL = u }
        copy.container = v.container ?? copy.container
        copy.videoCodec = v.videoCodec ?? copy.videoCodec
        copy.audioCodec = v.audioCodec ?? copy.audioCodec
        copy.audioChannels = v.audioChannels ?? copy.audioChannels
        copy.videoRange = v.videoRange
        copy.width = v.width ?? copy.width
        copy.height = v.height ?? copy.height
        return copy
    }

    var formatBadge: String {
        var parts: [String] = []
        if let c = container { parts.append(c.uppercased()) }
        if let v = videoCodec { parts.append(v.uppercased()) }
        if let r = videoRange, r.uppercased() != "SDR" { parts.append(r) }
        if let st = stereo { parts.append(st.label.replacingOccurrences(of: "3D · ", with: "3D ")) }
        if let a = audioCodec {
            var s = a.uppercased()
            if let ch = audioChannels { s += " \(channelLabel(ch))" }
            parts.append(s)
        }
        return parts.joined(separator: " · ")
    }

    private func channelLabel(_ ch: Int) -> String {
        switch ch {
        case 1: return "1.0"
        case 2: return "2.0"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(ch)ch"
        }
    }

    var runtimeText: String? {
        guard let m = runtimeMinutes else { return nil }
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    static func == (lhs: MediaItem, rhs: MediaItem) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Common surface for the two server clients.
@MainActor
protocol MediaServerClient: ObservableObject {
    var source: MediaSource { get }
    var isSignedIn: Bool { get }
    var isBusy: Bool { get }
    var items: [MediaItem] { get }
    var errorMessage: String? { get set }
    func loadLibrary() async
    func signOut()
}

enum PlaybackReportState { case started, progress, stopped }
