import Foundation

/// The visitor id ("visitorData") YouTube gives every browser on its first page load. Player
/// requests without one get "Sign in to confirm you're not a bot"; with one, the VISIONOS
/// client answers normally. Fetched from the home page (same as yt-dlp's webpage step),
/// cached for a week, refreshed when YouTube bot-checks anyway.
actor VisitorID {
    static let shared = VisitorID()

    private var value: String?
    private var fetchedAt: Date?
    private var inFlight: Task<String?, Never>?
    private static let valueKey = "yt.visitorData"
    private static let dateKey = "yt.visitorDataDate"

    init() {
        value = UserDefaults.standard.string(forKey: Self.valueKey)
        fetchedAt = UserDefaults.standard.object(forKey: Self.dateKey) as? Date
    }

    func get(refresh: Bool = false) async -> String? {
        if !refresh, let value, let fetchedAt, Date().timeIntervalSince(fetchedAt) < 7 * 86_400 { return value }
        if let task = inFlight {
            return await task.value ?? value
        }
        let task = Task { await Self.fetch() }
        inFlight = task
        let fresh = await task.value
        inFlight = nil
        guard let fresh else { return value }
        value = fresh
        fetchedAt = Date()
        UserDefaults.standard.set(fresh, forKey: Self.valueKey)
        UserDefaults.standard.set(fetchedAt, forKey: Self.dateKey)
        return fresh
    }

    private static func fetch() async -> String? {
        var req = URLRequest(url: URL(string: "https://www.youtube.com/")!)
        req.setValue(InnerTubeClient.Client.visionOS.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("en-GB,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let html = String(data: data, encoding: .utf8) else { return nil }
        return HLSVariantPicker.firstCapture(#""VISITOR_DATA":"([^"]+)""#, in: html)
    }
}

/// Turns YouTube's HLS master (~30 variants) into a local master with exactly one video
/// variant and its audio rendition, for FFmpeg.
///
/// Why not hand FFmpeg the master directly: FFmpeg opens every variant while probing (slow
/// start: the 4K ones are ~25 MB a segment), and one variant it can't open fails the whole open.
/// HDR (PQ) variants are allowed when `preferHDR` is on; their init segments carry both `mdcv`
/// and `SmDm`, which needs the backported mov fix in Vendor/FFmpegKit (stock 6.1 rejects them).
/// AV1 is skipped: neither the Vision Pro (M2) nor the Apple TV decodes it in hardware.
///
/// The local file needs `protocol_whitelist` to include https (set in `FFmpegSession`). FFmpeg
/// then requests segments with its own User-Agent; googlevideo accepts that for HLS.
enum HLSVariantPicker {
    struct Picked {
        let url: URL
        let label: String
    }

    static func localMaster(for master: URL, videoId: String, userAgent: String, maxHeight: Int, preferHDR: Bool) async -> Picked? {
        var req = URLRequest(url: master)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8),
              let picked = pick(master: text, maxHeight: maxHeight, preferHDR: preferHDR, baseURL: master) else { return nil }

        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("youtube-hls", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        pruneCache(in: dir)
        let safeId = videoId.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let file = dir.appendingPathComponent("\(safeId).m3u8")
        // Route playlists and segments through the loopback proxy so googlevideo.com never sees
        // an idle socket while KSPlayer's read thread is paused, and any mid-segment reset is
        // retried transparently before bytes reach FFmpeg.
        let playlistText = YouTubeHLSProxy.shared.proxyMasterPlaylist(picked.playlist, userAgent: userAgent) ?? picked.playlist
        do {
            try playlistText.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return Picked(url: file, label: picked.label)
    }

    private static func pruneCache(in dir: URL) {
        let cutoff = Date().addingTimeInterval(-86_400)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles
        ) else { return }
        for u in urls where u.pathExtension.lowercased() == "m3u8" {
            if let mtime = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               mtime < cutoff {
                try? FileManager.default.removeItem(at: u)
            }
        }
    }

    private static func resolveMediaURI(_ line: String, relativeTo baseURL: URL?) -> String {
        guard let baseURL, let uri = attribute("URI", in: line), !uri.isEmpty,
              let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteString,
              resolved != uri else { return line }
        return line.replacingOccurrences(of: "URI=\"\(uri)\"", with: "URI=\"\(resolved)\"")
    }

    /// Pure part, kept separate so it is easy to reason about: returns the new master text.
    /// Pixel rate (w × h × fps) above which a *software-decoded* variant (VP9/AV1: VideoToolbox
    /// refuses them on the headset) is passed over when a cheaper one exists. 2160p60 VP9
    /// (497 Mpx/s) drops ~2 frames/s on the M2; 1440p60 (221) and 2160p30 (249) are fine.
    static let softwareDecodePixelRateBudget = 260_000_000.0

    static func pick(master: String, maxHeight: Int, preferHDR: Bool, baseURL: URL? = nil) -> (playlist: String, label: String)? {
        let lines = master.components(separatedBy: .newlines)
        struct Candidate {
            let shortSide: Int; let height: Int; let fps: Double; let hdr: Bool; let hwDecoded: Bool; let bandwidth: Int; let inf: String; let uri: String; let audio: String?; let codecs: String
            let width: Int
            /// True when this variant would be software-decoded faster than the headset can render it.
            var overBudget: Bool { !hwDecoded && Double(width * height) * max(fps, 30) > HLSVariantPicker.softwareDecodePixelRateBudget }
        }
        var best: Candidate?
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") && i + 1 < lines.count {
            let attrs = String(line.dropFirst("#EXT-X-STREAM-INF:".count))
            let codecs = attribute("CODECS", in: attrs) ?? ""
            let lowerCodecs = codecs.lowercased()
            let range = attribute("VIDEO-RANGE", in: attrs) ?? "SDR"
            let hdr = range == "PQ" || range == "HLG"
            guard range == "SDR" || (hdr && preferHDR), !lowerCodecs.contains("av01") else { continue }
            let size = (attribute("RESOLUTION", in: attrs) ?? "0x0").split(separator: "x").compactMap { Int($0) }
            let width = size.count == 2 ? size[0] : 0
            let height = size.count == 2 ? size[1] : 0
            let shortSide = min(width, height)
            guard shortSide > 0, shortSide <= maxHeight else { continue }
            let uri = lines[i + 1].trimmingCharacters(in: .whitespaces)
            guard !uri.isEmpty, !uri.hasPrefix("#") else { continue }
            let hwDecoded = lowerCodecs.hasPrefix("avc1") || lowerCodecs.hasPrefix("hvc1") || lowerCodecs.hasPrefix("hev1")
            let c = Candidate(
                shortSide: shortSide,
                height: height,
                fps: Double(attribute("FRAME-RATE", in: attrs) ?? "") ?? 0,
                hdr: hdr,
                hwDecoded: hwDecoded,          // at equal size H.264/HEVC win: guaranteed hardware decode
                bandwidth: Int(attribute("BANDWIDTH", in: attrs) ?? "") ?? 0,
                inf: line, uri: uri, audio: attribute("AUDIO", in: attrs), codecs: codecs,
                width: width)
            if let b = best {
                // Within the decode budget first; then size (short side), frame rate, HDR (only
                // offered when preferred), hardware-decoded codec, bandwidth.
                let better = (c.overBudget ? 0 : 1, c.shortSide, c.fps, c.hdr ? 1 : 0, c.hwDecoded ? 1 : 0, c.bandwidth)
                    > (b.overBudget ? 0 : 1, b.shortSide, b.fps, b.hdr ? 1 : 0, b.hwDecoded ? 1 : 0, b.bandwidth)
                if better { best = c }
            } else {
                best = c
            }
        }
        guard let best else { return nil }

        var out = ["#EXTM3U", "#EXT-X-INDEPENDENT-SEGMENTS"]
        if let group = best.audio {
            let renditions = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") && $0.contains("TYPE=AUDIO") && $0.contains("GROUP-ID=\"\(group)\"") }
            // Dubbed videos carry one rendition per language and YouTube's DEFAULT is not the
            // original. Prefer the original, then the device's languages, then DEFAULT, then
            // the first; keep every rendition (first = preferred) so the audio menu can switch —
            // the player only downloads the selected one.
            let preferred = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier }
            func lang(_ r: String) -> String { (attribute("LANGUAGE", in: r) ?? "").lowercased().split(separator: "-").first.map(String.init) ?? "" }
            let chosen = renditions.first(where: { (attribute("NAME", in: $0) ?? "").lowercased().contains("original") })
                ?? preferred.lazy.compactMap({ p in renditions.first(where: { lang($0) == p }) }).first
                ?? renditions.first(where: { $0.contains("DEFAULT=YES") })
                ?? renditions.first
            if let chosen {
                func strip(_ r: String, default isDefault: Bool) -> String {
                    var s = resolveMediaURI(r, relativeTo: baseURL)
                        .replacingOccurrences(of: ",DEFAULT=YES", with: "").replacingOccurrences(of: ",DEFAULT=NO", with: "")
                        .replacingOccurrences(of: ",AUTOSELECT=YES", with: "").replacingOccurrences(of: ",AUTOSELECT=NO", with: "")
                    s += isDefault ? ",DEFAULT=YES,AUTOSELECT=YES" : ",DEFAULT=NO,AUTOSELECT=NO"
                    return s
                }
                out.append(strip(chosen, default: true))
                for r in renditions where r != chosen { out.append(strip(r, default: false)) }
                DiagLog.log("audio renditions: \(renditions.count), chosen \(attribute("NAME", in: chosen) ?? "?") [\(lang(chosen))] (device prefers \(preferred.prefix(2).joined(separator: ",")))", "youtube")
            }
        }
        out.append(best.inf)
        let resolvedURI = baseURL.flatMap { URL(string: best.uri, relativeTo: $0)?.absoluteString } ?? best.uri
        out.append(resolvedURI)

        let bestLower = best.codecs.lowercased()
        let codec = bestLower.hasPrefix("avc1") ? "H.264"
            : (bestLower.hasPrefix("hvc1") || bestLower.hasPrefix("hev1")) ? "HEVC"
            : bestLower.hasPrefix("vp09") ? "VP9"
            : (best.codecs.split(separator: ".").first.map(String.init) ?? "?")
        let fps = best.fps > 31 ? "\(Int(best.fps.rounded()))" : ""
        let label = "\(best.shortSide)p\(fps) \(codec)\(best.hdr ? " HDR" : "")"
        DiagLog.log("variant \(label) (\(best.width)x\(best.height), \(best.bandwidth / 1000) kb/s\(best.overBudget ? ", over software-decode budget" : "")); cap \(maxHeight)p, HDR \(preferHDR)", "youtube")
        return (out.joined(separator: "\n") + "\n", label)
    }

    /// Value of `KEY=value` or `KEY="value"` in an HLS attribute list.
    static func attribute(_ key: String, in attrs: String) -> String? {
        if let quoted = firstCapture("(?:^|,)\(key)=\"([^\"]*)\"", in: attrs) { return quoted }
        return firstCapture("(?:^|,)\(key)=([^,]*)", in: attrs)
    }

    static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
