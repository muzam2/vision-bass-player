import Foundation

/// Streams handed to Bass Player by another app — chiefly Nuvio (the Stremio-style media app),
/// whose iOS build sends a chosen stream to an external player through that player's URL
/// scheme. Nuvio knows Infuse, VLC, Outplayer and VidHub; Bass Player answers to the Outplayer
/// and VidHub schemes (not Infuse or VLC, which the owner may really have installed), so picking
/// "Outplayer" in Nuvio plays the stream here, sub-bass included. `bassplayer://` takes the same
/// form for anything else.
///
///     outplayer://x-callback-url/play?url=<stream>&filename=<title>
///     open-vidhub://x-callback-url/open?url=<stream>
///     bassplayer://play?url=<stream>&title=<title>&sub=<subtitle url>…
enum ExternalPlayLink {
    static let schemes: Set<String> = ["bassplayer", "outplayer", "open-vidhub"]

    /// Stream schemes FFmpeg can open for us.
    private static let streamSchemes: Set<String> = ["http", "https", "smb", "ftp", "rtmp", "rtsp"]

    /// The item to play for a link, or nil if it isn't one of ours or carries no usable stream.
    static func item(from link: URL) -> MediaItem? {
        guard let scheme = link.scheme?.lowercased(), schemes.contains(scheme),
              let components = URLComponents(url: link, resolvingAgainstBaseURL: false) else { return nil }
        let query = components.queryItems ?? []
        func value(_ name: String) -> String? {
            query.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        // URLComponents has already undone the sender's percent-encoding of the stream URL.
        guard let raw = value("url"), let stream = URL(string: raw),
              let streamScheme = stream.scheme?.lowercased(), streamSchemes.contains(streamScheme) else { return nil }

        let title = value("filename") ?? value("title") ?? fallbackTitle(for: stream)
        let subtitles = query.filter { $0.name.lowercased() == "sub" }
            .compactMap { $0.value }
            .compactMap { URL(string: $0) }
            .filter {
                guard let s = $0.scheme?.lowercased() else { return false }
                return s == "http" || s == "https"
            }
        let ext = (stream.path as NSString).pathExtension.lowercased()

        var item = MediaItem(
            id: "link:\(stableHash(stream.absoluteString))", source: .nuvio, title: title,
            subtitle: scheme == "bassplayer" ? "Shared link" : "From Nuvio",
            overview: nil, runtimeMinutes: nil, posterURL: nil,
            directURL: stream, avPlayerURL: stream,
            container: ext.isEmpty ? nil : ext, videoCodec: nil, audioCodec: nil, audioChannels: nil, videoRange: nil,
            isEpisode: false, width: nil, height: nil,
            stereo: StereoFormat.detect(name: title, path: stream.path, width: nil, height: nil, codecTag: nil),
            needsResolve: false, youtubeId: nil, userAgent: nil
        )
        item.subtitleURLs = subtitles
        item.projection = ScreenProjection.detect(name: title, path: stream.path)
        if item.projection != nil, item.stereo == nil {
            item.stereo = ScreenProjection.detectStereoForVR(name: title, path: stream.path)
        }
        return item
    }

    /// Something readable when the sender gave no title: the file name without its extension.
    private static func fallbackTitle(for stream: URL) -> String {
        let name = (stream.lastPathComponent as NSString).deletingPathExtension
        return name.isEmpty || name == "/" ? (stream.host ?? "Stream") : name
    }

    /// FNV-1a: the same id for the same stream across launches (resume position, recents),
    /// unlike `hashValue`.
    private static func stableHash(_ s: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}
