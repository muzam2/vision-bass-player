import Foundation
import Combine

// Debrid inside Bass Player: a torrent result from an addon (info hash, no link) is handed to
// the user's debrid service, which returns a direct HTTPS link to the file — no peer-to-peer
// traffic from the headset. Ported from Nuvio's direct-debrid resolvers (tapframe/NuvioMobile,
// features/debrid, GPL-3.0): Real-Debrid, TorBox and Premiumize, API key as a bearer token.

enum DebridProvider: String, CaseIterable, Identifiable, Codable {
    case realDebrid, torbox, premiumize
    var id: String { rawValue }

    var label: String {
        switch self {
        case .realDebrid: return "Real-Debrid"
        case .torbox: return "TorBox"
        case .premiumize: return "Premiumize"
        }
    }

    /// Where the user finds their API key.
    var keyPage: String {
        switch self {
        case .realDebrid: return "real-debrid.com/apitoken"
        case .torbox: return "torbox.app/settings"
        case .premiumize: return "premiumize.me/account"
        }
    }
}

enum DebridError: LocalizedError {
    case notConfigured, badKey, notCached(String), noVideoFile, failed(String)
    var errorDescription: String? {
        switch self {
        case .notConfigured: return "No debrid service set up (Nuvio → Addons → Debrid)."
        case .badKey: return "The debrid service rejected the API key."
        case .notCached(let p): return "Not cached on \(p) yet — pick another stream."
        case .noVideoFile: return "No video file in that torrent matches."
        case .failed(let m): return m
        }
    }
}

/// The chosen service and its key (key in the Keychain).
@MainActor
final class DebridSettings: ObservableObject {
    @Published var provider: DebridProvider? {
        didSet {
            UserDefaults.standard.set(provider?.rawValue, forKey: "debrid.provider")
            apiKey = provider.flatMap { Keychain.get(Self.account($0)) } ?? ""
            status = nil
        }
    }
    @Published private(set) var apiKey = ""
    /// Result of the last key check, for the settings screen.
    @Published private(set) var status: String?

    var isConfigured: Bool { provider != nil && !apiKey.isEmpty }

    init() {
        provider = DebridProvider(rawValue: UserDefaults.standard.string(forKey: "debrid.provider") ?? "")
        apiKey = provider.flatMap { Keychain.get(Self.account($0)) } ?? ""
    }

    func setKey(_ key: String) {
        guard let provider else { return }
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if k.isEmpty { Keychain.delete(Self.account(provider)) } else { Keychain.set(k, for: Self.account(provider)) }
        apiKey = k
        status = nil
    }

    func check() async {
        guard let targetProvider = provider, !apiKey.isEmpty else { status = nil; return }
        let targetKey = apiKey
        status = "Checking…"
        let ok = await DebridResolver.validate(provider: targetProvider, apiKey: targetKey)
        guard provider == targetProvider, apiKey == targetKey else { return }
        status = ok ? "Key works" : "Key rejected"
    }

    private static func account(_ p: DebridProvider) -> String { "debrid.\(p.rawValue)" }
}

/// One torrent → one direct link.
enum DebridResolver {
    struct Request {
        var infoHash: String
        var trackers: [String]
        var fileIdx: Int?
        var filename: String?
        var season: Int?
        var episode: Int?
    }

    struct Result {
        var url: URL
        var filename: String?
    }

    static func resolve(_ r: Request, provider: DebridProvider, apiKey: String) async throws -> Result {
        let magnet = magnetURI(infoHash: r.infoHash, trackers: r.trackers)
        switch provider {
        case .realDebrid: return try await realDebrid(r, magnet: magnet, key: apiKey)
        case .torbox: return try await torbox(r, magnet: magnet, key: apiKey)
        case .premiumize: return try await premiumize(r, magnet: magnet, key: apiKey)
        }
    }

    static func validate(provider: DebridProvider, apiKey: String) async -> Bool {
        let url: String
        switch provider {
        case .realDebrid: url = "https://api.real-debrid.com/rest/1.0/user"
        case .torbox: url = "https://api.torbox.app/v1/api/user/me"
        case .premiumize: url = "https://www.premiumize.me/api/account/info"
        }
        guard let result = try? await call("GET", url, key: apiKey) else { return false }
        if provider == .premiumize { return (result.0["status"] as? String) == "success" }
        return (200..<300).contains(result.1)
    }

    // MARK: Real-Debrid

    private static func realDebrid(_ r: Request, magnet: String, key: String) async throws -> Result {
        let base = "https://api.real-debrid.com/rest/1.0"
        let (added, s1) = try await call("POST", "\(base)/torrents/addMagnet", key: key, form: ["magnet": magnet])
        try checkAuth(s1)
        guard let id = added["id"] as? String else { throw DebridError.failed(errorText(added) ?? "Real-Debrid didn't take the magnet.") }
        var done = false
        defer {
            if !done { Task { _ = try? await call("DELETE", "\(base)/torrents/delete/\(id)", key: key) } }
        }
        var files: [DebridFile] = []
        for attempt in 0..<6 {
            let (info, sInfo) = try await call("GET", "\(base)/torrents/info/\(id)", key: key)
            try checkAuth(sInfo)
            let st = (info["status"] as? String) ?? ""
            if ["error", "magnet_error", "virus", "dead"].contains(st) {
                throw DebridError.failed(errorText(info) ?? "Real-Debrid failed (\(st)).")
            }
            files = (info["files"] as? [[String: Any]] ?? []).compactMap {
                guard let fid = $0["id"] as? Int, let path = $0["path"] as? String else { return nil }
                return DebridFile(id: String(fid), name: path, size: ($0["bytes"] as? NSNumber)?.int64Value ?? 0)
            }
            if st != "magnet_conversion" && !files.isEmpty { break }
            if attempt < 5 { try await Task.sleep(nanoseconds: 500_000_000) }
        }
        // Real-Debrid numbers files from 1 in torrent order, so fileIdx (0-based) maps to id+1.
        guard let file = choose(files, r, idForIndex: { String($0 + 1) }) else { throw DebridError.noVideoFile }
        let (sel, sSel) = try await call("POST", "\(base)/torrents/selectFiles/\(id)", key: key, form: ["files": file.id])
        try checkAuth(sSel)
        guard (200..<300).contains(sSel) else {
            throw DebridError.failed(errorText(sel) ?? "Real-Debrid rejected file selection (HTTP \(sSel)).")
        }
        // A cached torrent is "downloaded" at once; anything else would have to download first.
        var link: String?
        for attempt in 0..<4 {
            let (after, sAfter) = try await call("GET", "\(base)/torrents/info/\(id)", key: key)
            try checkAuth(sAfter)
            let st = (after["status"] as? String) ?? ""
            if st == "downloaded", let l = (after["links"] as? [String])?.first {
                link = l
                break
            }
            if st == "downloading" || st == "queued" {
                throw DebridError.notCached("Real-Debrid")
            }
            if ["error", "magnet_error", "virus", "dead"].contains(st) {
                throw DebridError.failed(errorText(after) ?? "Real-Debrid failed (\(st)).")
            }
            if attempt < 3 { try await Task.sleep(nanoseconds: 700_000_000) }
        }
        guard let link else { throw DebridError.notCached("Real-Debrid") }
        let (un, s2) = try await call("POST", "\(base)/unrestrict/link", key: key, form: ["link": link])
        try checkAuth(s2)
        guard let dl = (un["download"] as? String).flatMap(URL.init(string:)) else {
            throw DebridError.failed(errorText(un) ?? "Real-Debrid gave no download link.")
        }
        done = true
        return Result(url: dl, filename: (un["filename"] as? String) ?? file.leafName)
    }

    // MARK: TorBox

    private static func torbox(_ r: Request, magnet: String, key: String) async throws -> Result {
        let base = "https://api.torbox.app/v1/api"
        let (created, s1) = try await call("POST", "\(base)/torrents/createtorrent", key: key,
                                           multipart: ["magnet": magnet, "add_only_if_cached": "true", "allow_zip": "false"])
        try checkAuth(s1)
        let data = created["data"] as? [String: Any]
        guard (created["success"] as? Bool) != false,
              let tid = (data?["torrent_id"] as? Int) ?? (data?["id"] as? Int) else {
            let errCode = (created["error"] as? String) ?? ""
            let detail = (created["detail"] as? String) ?? (created["message"] as? String) ?? ""
            let combined = [errCode, detail].filter { !$0.isEmpty }.joined(separator: ": ")
            let upper = errCode.uppercased()
            if combined.lowercased().contains("cach") || upper == "NO_CACHED_TORRENT" || upper == "NOT_CACHED" {
                throw DebridError.notCached("TorBox")
            }
            throw DebridError.failed(combined.isEmpty ? "TorBox didn't take the magnet." : combined)
        }
        let (list, sList) = try await call("GET", "\(base)/torrents/mylist?id=\(tid)&bypass_cache=true", key: key)
        try checkAuth(sList)
        let files: [DebridFile] = ((list["data"] as? [String: Any])?["files"] as? [[String: Any]] ?? []).compactMap {
            guard let fid = $0["id"] as? Int else { return nil }
            let name = ($0["name"] as? String) ?? ($0["short_name"] as? String) ?? ""
            return DebridFile(id: String(fid), name: name, size: ($0["size"] as? NSNumber)?.int64Value ?? 0)
        }
        guard let file = choose(files, r, idForIndex: { String($0) }) else { throw DebridError.noVideoFile }
        var dlComps = URLComponents(string: "\(base)/torrents/requestdl")
        dlComps?.queryItems = [
            .init(name: "token", value: key),
            .init(name: "torrent_id", value: String(tid)),
            .init(name: "file_id", value: file.id),
            .init(name: "zip_link", value: "false"),
            .init(name: "redirect", value: "false"),
        ]
        guard let dlURL = dlComps?.url?.absoluteString else { throw DebridError.failed("Bad TorBox URL") }
        let (dl, sDl) = try await call("GET", dlURL, key: key)
        try checkAuth(sDl)
        guard (dl["success"] as? Bool) != false,
              let url = (dl["data"] as? String).flatMap(URL.init(string:)) else {
            throw DebridError.failed(errorText(dl) ?? "TorBox gave no download link.")
        }
        return Result(url: url, filename: file.leafName)
    }

    // MARK: Premiumize

    private static func premiumize(_ r: Request, magnet: String, key: String) async throws -> Result {
        let (resp, s1) = try await call("POST", "https://www.premiumize.me/api/transfer/directdl", key: key, form: ["src": magnet])
        try checkAuth(s1)
        guard (resp["status"] as? String) == "success" else {
            let msg = errorText(resp) ?? ""
            throw msg.isEmpty || msg.lowercased().contains("cach") ? DebridError.notCached("Premiumize") : DebridError.failed(msg)
        }
        let content = resp["content"] as? [[String: Any]] ?? []
        let files: [DebridFile] = content.enumerated().compactMap { i, f in
            guard let path = f["path"] as? String else { return nil }
            return DebridFile(id: String(i), name: path, size: (f["size"] as? NSNumber)?.int64Value ?? 0)
        }
        guard let file = choose(files, r, idForIndex: { String($0) }), let i = Int(file.id),
              let url = ((content[i]["link"] as? String) ?? (content[i]["stream_link"] as? String)).flatMap(URL.init(string:)) else {
            throw DebridError.noVideoFile
        }
        return Result(url: url, filename: file.leafName)
    }

    // MARK: File choice

    struct DebridFile {
        var id: String
        var name: String
        var size: Int64
        var leafName: String { (name as NSString).lastPathComponent }
    }

    private static let videoExtensions: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "webm", "wmv", "mpg", "mpeg"]

    /// The addon's file name, else the episode by SxxEyy / 1x02, else the addon's file index,
    /// else the biggest video.
    static func choose(_ files: [DebridFile], _ r: Request, idForIndex: (Int) -> String) -> DebridFile? {
        let videos = files.filter { videoExtensions.contains(($0.name as NSString).pathExtension.lowercased()) }
        let pool = videos.isEmpty ? files : videos
        guard !pool.isEmpty else { return nil }
        if let want = r.filename, !want.isEmpty {
            let wantLeaf = (want as NSString).lastPathComponent.lowercased()
            if let f = pool.first(where: { $0.leafName.lowercased() == wantLeaf }) {
                return f
            }
        }
        if let s = r.season, let e = r.episode {
            let patterns = [
                String(format: "s0*%d[ ._-]*e0*%d(?![0-9])", s, e),
                String(format: "(?<![0-9])0*%dx0*%d(?![0-9])", s, e),
            ]
            let hits = pool.filter { f in
                patterns.contains { f.leafName.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
            }
            if let best = hits.max(by: { $0.size < $1.size }) { return best }
        }
        if let idx = r.fileIdx, let f = files.first(where: { $0.id == idForIndex(idx) }) { return f }
        return pool.max { $0.size < $1.size }
    }

    // MARK: Magnet and HTTP

    static func magnetURI(infoHash: String, trackers: [String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let tr = Array(Set(trackers.filter { !$0.isEmpty })).sorted()
            .map { "&tr=" + ($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0) }
            .joined()
        return "magnet:?xt=urn:btih:\(infoHash.lowercased())\(tr)"
    }

    private static func checkAuth(_ status: Int) throws {
        if status == 401 || status == 403 { throw DebridError.badKey }
    }

    private static func errorText(_ j: [String: Any]) -> String? {
        (j["error"] as? String) ?? (j["detail"] as? String) ?? (j["message"] as? String)
    }

    /// JSON request with the key as a bearer token. Returns the body (empty when not JSON) and
    /// the HTTP status. Never logs the key or the links.
    private static func call(_ method: String, _ url: String, key: String,
                             form: [String: String]? = nil, multipart: [String: String]? = nil) async throws -> ([String: Any], Int) {
        guard let u = URL(string: url) else { throw DebridError.failed("Bad debrid URL") }
        var req = URLRequest(url: u)
        req.httpMethod = method
        req.timeoutInterval = 25
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("BassPlayer/0.2", forHTTPHeaderField: "User-Agent")
        if let form {
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = form.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
                .joined(separator: "&").data(using: .utf8)
        } else if let multipart {
            let boundary = "BassPlayer\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            var body = ""
            for (k, v) in multipart {
                body += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n"
            }
            body += "--\(boundary)--\r\n"
            req.httpBody = body.data(using: .utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (json, status)
    }
}
