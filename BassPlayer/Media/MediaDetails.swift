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
}
