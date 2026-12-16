import Foundation

/// A timed playback segment reported by Plex or Jellyfin (opening intro, end credits).
struct MediaMarker: Hashable, Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case intro, credits
    }
    let kind: Kind
    /// Seconds from stream start.
    let start: Double
    /// Seconds from stream start.
    let end: Double
}

/// One selectable file version of a movie or episode (e.g. 4K HDR vs 1080p SDR).
struct MediaVersion: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let directURL: URL?
    let avPlayerURL: URL?
    let container: String?
    let videoCodec: String?
    let audioCodec: String?
    let audioChannels: Int?
    let videoRange: String?
    let width: Int?
    let height: Int?
}

/// Rich Plex / Jellyfin metadata shown on the Movie & Episode detail screen.
struct MediaDetails: Sendable {
    struct CastMember: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let role: String?
        let thumbURL: URL?
    }

    var item: MediaItem
    var tagline: String?
    var contentRating: String?
    var rating: Double?
    var year: Int?
    var airedDate: String?
    var studio: String?
    var genres: [String] = []
    var directors: [String] = []
    var writers: [String] = []
    var cast: [CastMember] = []
    var audioTracks: [String] = []
    var subtitleTracks: [String] = []
    var isWatched: Bool = false
    var markers: [MediaMarker] = []
    /// Full-width backdrop image (series backdrop for episodes, film backdrop for movies).
    var backdropURL: URL?
    /// Alternate file versions (multi-version movies/episodes on Plex or Jellyfin).
    var versions: [MediaVersion] = []
}
