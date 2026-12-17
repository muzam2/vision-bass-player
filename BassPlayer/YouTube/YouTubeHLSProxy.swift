import Foundation

/// Local loopback HTTP proxy for YouTube HLS playlists and segments.
///
/// Why this exists: KSPlayer pauses FFmpeg's read thread whenever its packet buffer hits
/// `maxBufferDuration` until the buffer drains to half (up to 30 s with a 60 s buffer), or
/// indefinitely while the user is paused. When FFmpeg reads segments directly from
/// `googlevideo.com`, pausing mid-segment leaves the HTTPS socket idle until Google resets it
/// (`IO error: Connection reset by peer`). FFmpeg's HLS demuxer treats a mid-segment read error
/// as early EOF and moves on, feeding truncated PES/fMP4 packets that corrupt frames and wedge
/// VideoToolbox (`-12909`) until the stall watchdog reopens the stream.
///
/// Proxying over `LoopbackHTTPServer` decouples the two sides: each ~5 s segment is downloaded
/// completely (~100 ms) through Apple's `URLSession` (HTTP/2 & HTTP/3, with automatic retry on
/// reset/truncation), and only the verified complete bytes are served to FFmpeg over 127.0.0.1.
/// Even if FFmpeg stops reading for minutes, `googlevideo.com` never sees a stalled socket and
/// FFmpeg never receives a truncated segment.
final class YouTubeHLSProxy: @unchecked Sendable {
    static let shared = YouTubeHLSProxy()

    private struct FetchResult: Sendable {
        let data: Data
        let contentType: String
        let finalURL: URL
    }

    private enum FetchError: Error {
        case httpStatus(Int)
        case truncated(got: Int, expected: Int64)
        case emptyBody
    }

    private final class Session {
        let id: Int
        let userAgent: String
        var nextPlaylistID = 1
        var nextSegmentID = 1
        var playlists: [Int: URL] = [:]
        var playlistIDByURL: [URL: Int] = [:]
        var segments: [Int: (url: URL, isInit: Bool)] = [:]
        var segmentIDByURL: [URL: Int] = [:]
        var vodPlaylists: [Int: Data] = [:]
        var initCache: [Int: (data: Data, contentType: String)] = [:]
        var segCache: [Int: (data: Data, contentType: String)] = [:]
        var segLRU: [Int] = []
        var segCacheBytes = 0

        init(id: Int, userAgent: String) {
            self.id = id
            self.userAgent = userAgent
        }

        func registerPlaylist(_ url: URL) -> Int {
            if let existing = playlistIDByURL[url] { return existing }
            let pid = nextPlaylistID
            nextPlaylistID += 1
            playlists[pid] = url
            playlistIDByURL[url] = pid
            return pid
        }

        func registerSegment(_ url: URL, isInit: Bool) -> Int {
            if let existing = segmentIDByURL[url] {
                if isInit, let cur = segments[existing], !cur.isInit {
                    segments[existing] = (cur.url, true)
                }
                return existing
            }
            let sid = nextSegmentID
            nextSegmentID += 1
            segments[sid] = (url, isInit)
            segmentIDByURL[url] = sid
            return sid
        }
    }

    private let lock = NSLock()
    private let token = UUID().uuidString
    private let server = LoopbackHTTPServer(
        name: "youtube hls proxy",
        logCategory: "youtube",
        queueLabel: "bassplayer.youtube.hls"
    )
    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 45
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: cfg)
    }()

    private var nextSessionID = 1
    private var sessions: [Int: Session] = [:]
    private var sessionOrder: [Int] = []
    private var inFlight: [String: Task<FetchResult, Error>] = [:]

    private static let maxSessions = 2
    private static let maxSegCacheBytes = 32 * 1024 * 1024
    private static let maxSegCacheCount = 4
    private static let maxInitCacheEntryBytes = 2 * 1024 * 1024
    private static let maxFetchAttempts = 4
    private static let uriAttrRegex = try! NSRegularExpression(pattern: #"URI="([^"]+)""#)

    private init() {
        server.handler = { [weak self] request, responder in self?.serve(request, responder) }
    }

    // MARK: - Playlist rewriting

    /// Rewrite the single-variant master playlist produced by `HLSVariantPicker.pick` so its
    /// video and audio media playlists point to this loopback proxy. Returns `nil` if the local
    /// listener could not start (caller then falls back to direct URLs).
    func proxyMasterPlaylist(_ master: String, userAgent: String) -> String? {
        guard let port = server.ensureStarted() else { return nil }
        let session: Session = lock.withLock {
            let sid = nextSessionID
            nextSessionID += 1
            let s = Session(id: sid, userAgent: userAgent)
            sessions[sid] = s
            sessionOrder.append(sid)
            while sessionOrder.count > Self.maxSessions {
                let evicted = sessionOrder.removeFirst()
                sessions.removeValue(forKey: evicted)
            }
            return s
        }

        var playlistCount = 0
        let lines = master.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var out: [String] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                out.append(line)
                continue
            }
            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-MEDIA:") {
                    let rewritten = rewriteURIAttributes(in: line, baseURL: nil) { upstream in
                        let pid = self.lock.withLock { session.registerPlaylist(upstream) }
                        playlistCount += 1
                        return self.playlistProxyURL(port: port, sessionID: session.id, playlistID: pid)
                    }
                    out.append(rewritten)
                } else {
                    out.append(line)
                }
                continue
            }
            if let upstream = URL(string: trimmed), upstream.scheme?.hasPrefix("http") == true {
                let pid = lock.withLock { session.registerPlaylist(upstream) }
                playlistCount += 1
                out.append(playlistProxyURL(port: port, sessionID: session.id, playlistID: pid))
            } else {
                out.append(line)
            }
        }
        guard playlistCount > 0 else { return nil }
        DiagLog.log("hls proxy session \(session.id) ready on 127.0.0.1:\(port) (\(playlistCount) playlists)", "youtube")
        return out.joined(separator: "\n")
    }

    private func playlistProxyURL(port: UInt16, sessionID: Int, playlistID: Int) -> String {
        "http://127.0.0.1:\(port)/yt/\(token)/\(sessionID)/p/\(playlistID).m3u8"
    }

    private func segmentProxyURL(port: UInt16, sessionID: Int, segmentID: Int, ext: String) -> String {
        "http://127.0.0.1:\(port)/yt/\(token)/\(sessionID)/s/\(segmentID).\(ext)"
    }

    /// Replace every `URI="..."` attribute in an HLS tag line using `rewrite`.
    private func rewriteURIAttributes(in line: String, baseURL: URL?, rewrite: (URL) -> String) -> String {
        let ns = line as NSString
        let matches = Self.uriAttrRegex.matches(in: line, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return line }
        var result = line
        for m in matches.reversed() {
            guard m.numberOfRanges > 1,
                  let fullRange = Range(m.range(at: 0), in: result),
                  let uriRange = Range(m.range(at: 1), in: result) else { continue }
            let raw = String(result[uriRange])
            guard let resolved = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  resolved.scheme?.hasPrefix("http") == true else { continue }
            let replacement = rewrite(resolved)
            result.replaceSubrange(fullRange, with: "URI=\"\(replacement)\"")
        }
        return result
    }

    // MARK: - HTTP serving

    private func serve(_ request: LoopbackHTTPServer.Request, _ responder: LoopbackHTTPServer.Responder) {
        guard request.method == "GET" || request.method == "HEAD" else {
            responder.send(status: 403, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            return
        }
        // Path format: /yt/<token>/<sessionID>/(p|s)/<itemID>[.ext]
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 5, parts[0] == "yt", parts[1] == token,
              let sid = Int(parts[2]) else {
            responder.send(status: 404, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            return
        }
        let kind = parts[3]
        let rawID = parts[4].split(separator: ".", maxSplits: 1).first.map(String.init) ?? parts[4]
        guard let itemID = Int(rawID) else {
            responder.send(status: 404, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            return
        }
        guard let session = lock.withLock({ sessions[sid] }) else {
            responder.send(status: 404, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            return
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            if kind == "p" {
                await self.servePlaylist(session: session, playlistID: itemID, request: request, responder: responder)
            } else if kind == "s" {
                await self.serveSegment(session: session, segmentID: itemID, request: request, responder: responder)
            } else {
                responder.send(status: 404, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            }
        }
    }

    private func servePlaylist(
        session: Session,
        playlistID: Int,
        request: LoopbackHTTPServer.Request,
        responder: LoopbackHTTPServer.Responder
    ) async {
        if let cached = lock.withLock({ session.vodPlaylists[playlistID] }) {
            sendBytes(cached, contentType: "application/vnd.apple.mpegurl", request: request, responder: responder)
            return
        }
        guard let upstream = lock.withLock({ session.playlists[playlistID] }),
              let port = server.ensureStarted() else {
            responder.send(status: 404, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            return
        }
        do {
            let fetched = try await coalescedFetch(
                key: "\(session.id):p:\(playlistID)",
                url: upstream,
                userAgent: session.userAgent,
                label: "playlist \(playlistID)"
            )
            let text = String(decoding: fetched.data, as: UTF8.self)
            let rewritten = rewriteMediaPlaylist(text, baseURL: fetched.finalURL, port: port, session: session)
            let body = Data(rewritten.utf8)
            if rewritten.contains("#EXT-X-ENDLIST") {
                lock.withLock { session.vodPlaylists[playlistID] = body }
            }
            sendBytes(body, contentType: "application/vnd.apple.mpegurl", request: request, responder: responder)
        } catch {
            DiagLog.log("hls proxy playlist \(playlistID) failed: \(errorDescription(error))", "youtube")
            responder.send(status: statusCode(for: error), headers: ["Content-Length": "0", "Connection": "close"], body: nil)
        }
    }

    private func rewriteMediaPlaylist(_ text: String, baseURL: URL, port: UInt16, session: Session) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        // FFmpeg's hls.c rejects extensionless segment URLs against `allowed_segment_extensions`.
        // Match the playlist container (fMP4 playlists carry #EXT-X-MAP; MPEG-TS playlists do not).
        let isFMP4 = normalized.contains("#EXT-X-MAP:")
        let segmentExt = isFMP4 ? "m4s" : "ts"
        let lines = normalized.components(separatedBy: "\n")
        var out: [String] = []
        out.reserveCapacity(lines.count)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                out.append(line)
                continue
            }
            if trimmed.hasPrefix("#") {
                if trimmed.contains("URI=\"") {
                    let isInit = trimmed.hasPrefix("#EXT-X-MAP:")
                    let tagExt = isInit ? "mp4" : segmentExt
                    let rewritten = rewriteURIAttributes(in: line, baseURL: baseURL) { resolved in
                        let segID = self.lock.withLock { session.registerSegment(resolved, isInit: isInit) }
                        return self.segmentProxyURL(port: port, sessionID: session.id, segmentID: segID, ext: tagExt)
                    }
                    out.append(rewritten)
                } else {
                    out.append(line)
                }
                continue
            }
            if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
               resolved.scheme?.hasPrefix("http") == true {
                let segID = lock.withLock { session.registerSegment(resolved, isInit: false) }
                out.append(segmentProxyURL(port: port, sessionID: session.id, segmentID: segID, ext: segmentExt))
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private func serveSegment(
        session: Session,
        segmentID: Int,
        request: LoopbackHTTPServer.Request,
        responder: LoopbackHTTPServer.Responder
    ) async {
        let cached: (data: Data, contentType: String)? = lock.withLock {
            if let hit = session.initCache[segmentID] { return hit }
            if let hit = session.segCache[segmentID] {
                if let idx = session.segLRU.firstIndex(of: segmentID) {
                    session.segLRU.remove(at: idx)
                    session.segLRU.append(segmentID)
                }
                return hit
            }
            return nil
        }
        if let cached {
            sendBytes(cached.data, contentType: cached.contentType, request: request, responder: responder)
            return
        }
        guard let entry = lock.withLock({ session.segments[segmentID] }) else {
            responder.send(status: 404, headers: ["Content-Length": "0", "Connection": "close"], body: nil)
            return
        }
        do {
            let fetched = try await coalescedFetch(
                key: "\(session.id):s:\(segmentID)",
                url: entry.url,
                userAgent: session.userAgent,
                label: "seg \(segmentID)"
            )
            cacheSegment(fetched.data, contentType: fetched.contentType, segmentID: segmentID, isInit: entry.isInit, in: session)
            sendBytes(fetched.data, contentType: fetched.contentType, request: request, responder: responder)
        } catch {
            DiagLog.log("hls proxy seg \(segmentID) failed: \(errorDescription(error))", "youtube")
            responder.send(status: statusCode(for: error), headers: ["Content-Length": "0", "Connection": "close"], body: nil)
        }
    }

    private func cacheSegment(_ data: Data, contentType: String, segmentID: Int, isInit: Bool, in session: Session) {
        lock.withLock {
            if isInit {
                if data.count <= Self.maxInitCacheEntryBytes {
                    session.initCache[segmentID] = (data, contentType)
                }
                return
            }
            guard data.count <= Self.maxSegCacheBytes else { return }
            if let old = session.segCache.removeValue(forKey: segmentID) {
                session.segCacheBytes -= old.data.count
                session.segLRU.removeAll { $0 == segmentID }
            }
            while !session.segLRU.isEmpty &&
                    (session.segCacheBytes + data.count > Self.maxSegCacheBytes ||
                     session.segLRU.count >= Self.maxSegCacheCount) {
                let oldest = session.segLRU.removeFirst()
                if let removed = session.segCache.removeValue(forKey: oldest) {
                    session.segCacheBytes -= removed.data.count
                }
            }
            session.segCache[segmentID] = (data, contentType)
            session.segLRU.append(segmentID)
            session.segCacheBytes += data.count
        }
    }

    private func sendBytes(
        _ data: Data,
        contentType: String,
        request: LoopbackHTTPServer.Request,
        responder: LoopbackHTTPServer.Responder
    ) {
        let size = Int64(data.count)
        let range: ClosedRange<Int64>?
        switch request.range(fileSize: size) {
        case .none:
            range = nil
        case .valid(let r):
            range = r
        case .unsatisfiable:
            responder.send(
                status: 416,
                headers: [
                    "Accept-Ranges": "bytes",
                    "Content-Range": "bytes */\(size)",
                    "Content-Length": "0",
                    "Connection": "close",
                ],
                body: nil
            )
            return
        }
        let body: Data
        let status: Int
        var headers: [String: String] = [
            "Accept-Ranges": "bytes",
            "Content-Type": contentType,
            "Connection": "close",
        ]
        if let r = range {
            status = 206
            headers["Content-Range"] = "bytes \(r.lowerBound)-\(r.upperBound)/\(size)"
            let base = data.startIndex
            let slice = data[(base + Int(r.lowerBound))...(base + Int(r.upperBound))]
            body = Data(slice)
        } else {
            status = 200
            body = data
        }
        headers["Content-Length"] = "\(body.count)"
        responder.send(status: status, headers: headers, body: request.method == "HEAD" ? nil : body)
    }

    // MARK: - Upstream fetch with retry & coalescing

    private func coalescedFetch(key: String, url: URL, userAgent: String, label: String) async throws -> FetchResult {
        let task: Task<FetchResult, Error> = lock.withLock {
            if let existing = inFlight[key] { return existing }
            let created = Task { [weak self] () throws -> FetchResult in
                guard let self else { throw CancellationError() }
                defer { self.lock.withLock { _ = self.inFlight.removeValue(forKey: key) } }
                return try await self.fetchWithRetry(url: url, userAgent: userAgent, label: label)
            }
            inFlight[key] = created
            return created
        }
        return try await task.value
    }

    private func fetchWithRetry(url: URL, userAgent: String, label: String) async throws -> FetchResult {
        let backoffsNs: [UInt64] = [150_000_000, 400_000_000, 900_000_000]
        var lastError: Error = FetchError.emptyBody
        for attempt in 1...Self.maxFetchAttempts {
            do {
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                let (data, resp) = try await urlSession.data(for: req)
                guard let http = resp as? HTTPURLResponse else {
                    throw FetchError.httpStatus(502)
                }
                guard (200..<300).contains(http.statusCode) else {
                    let err = FetchError.httpStatus(http.statusCode)
                    // Only retry transient server/rate errors, not 403/404/410.
                    let retryable = http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500
                    if !retryable { throw err }
                    lastError = err
                    if attempt < Self.maxFetchAttempts {
                        DiagLog.log("hls proxy retry \(attempt)/\(Self.maxFetchAttempts - 1) for \(label): HTTP \(http.statusCode)", "youtube")
                        try? await Task.sleep(nanoseconds: backoffsNs[min(attempt - 1, backoffsNs.count - 1)])
                        continue
                    }
                    throw err
                }
                if data.isEmpty {
                    let err = FetchError.emptyBody
                    lastError = err
                    if attempt < Self.maxFetchAttempts {
                        DiagLog.log("hls proxy retry \(attempt)/\(Self.maxFetchAttempts - 1) for \(label): empty body", "youtube")
                        try? await Task.sleep(nanoseconds: backoffsNs[min(attempt - 1, backoffsNs.count - 1)])
                        continue
                    }
                    throw err
                }
                // Guard against truncated responses when the body isn't transparently decompressed.
                let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
                let isPlain = encoding == nil || encoding == "identity"
                if isPlain, http.expectedContentLength > 0, Int64(data.count) < http.expectedContentLength {
                    let err = FetchError.truncated(got: data.count, expected: http.expectedContentLength)
                    lastError = err
                    if attempt < Self.maxFetchAttempts {
                        DiagLog.log("hls proxy retry \(attempt)/\(Self.maxFetchAttempts - 1) for \(label): truncated \(data.count)/\(http.expectedContentLength)", "youtube")
                        try? await Task.sleep(nanoseconds: backoffsNs[min(attempt - 1, backoffsNs.count - 1)])
                        continue
                    }
                    throw err
                }
                let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
                return FetchResult(data: data, contentType: contentType, finalURL: http.url ?? url)
            } catch let err as FetchError {
                throw err
            } catch {
                if Task.isCancelled { throw error }
                if let urlErr = error as? URLError, urlErr.code == .cancelled { throw error }
                lastError = error
                if attempt < Self.maxFetchAttempts {
                    DiagLog.log("hls proxy retry \(attempt)/\(Self.maxFetchAttempts - 1) for \(label): \(error.localizedDescription)", "youtube")
                    try? await Task.sleep(nanoseconds: backoffsNs[min(attempt - 1, backoffsNs.count - 1)])
                    continue
                }
                throw error
            }
        }
        throw lastError
    }

    private func statusCode(for error: Error) -> Int {
        if case FetchError.httpStatus(let code) = error {
            return (400...599).contains(code) ? code : 502
        }
        if let urlErr = error as? URLError, urlErr.code == .timedOut { return 504 }
        return 502
    }

    private func errorDescription(_ error: Error) -> String {
        switch error {
        case FetchError.httpStatus(let code): return "HTTP \(code)"
        case FetchError.truncated(let got, let expected): return "truncated \(got)/\(expected)"
        case FetchError.emptyBody: return "empty body"
        default: return error.localizedDescription
        }
    }
}
