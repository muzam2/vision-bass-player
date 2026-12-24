import Foundation
import SwiftUI
import Combine
import KSPlayer
#if canImport(UIKit)
import UIKit
#endif

/// Owns the one running playback: KSPlayer's coordinator (player layer, subtitle model, time
/// model) and the `FFmpegSession` (bass pipeline, progress, cinema-screen frame sink).
///
/// It lives on `LibraryStore`, not inside the player window, so the window can be dismissed
/// while the cinema screen shows the film and reopened afterwards without restarting anything.
@MainActor
final class PlaybackController: ObservableObject {
    let coordinator = KSVideoPlayer.Coordinator()
    @Published private(set) var session: FFmpegSession?
    @Published private(set) var item: MediaItem?
    @Published private(set) var url: URL?
    /// Mirror of the player layer's state, published (the coordinator's own is not).
    @Published private(set) var state: KSPlayerState = .initialized
    /// Why the last open/playback failed (shown by the player chrome with a Retry button).
    @Published private(set) var lastError: String?
    /// True while the player window has been dismissed in favour of the cinema screen; the
    /// player view's disappearance must not end playback then.
    var detachedForImmersive = false
    /// Sleep timer "End of episode": stop cleanly when the current item finishes instead of autoplaying.
    @Published var stopAfterCurrentItem = false
    /// Set when playback ended due to "End of episode" sleep timer so flat-window autoplay skips too.
    private(set) var stoppedBySleepTimer = false
    /// Cached next episode for async sources (e.g. Nuvio bingeGroup) so prompts/buttons stay synchronous.
    @Published private(set) var cachedNextEpisode: MediaItem?
    private var sessionSink: AnyCancellable?
    private weak var library: LibraryStore?
    private var leadMs = 0
    private var leadSink: AnyCancellable?
    private var appliedAudioPrefsURL: URL?
    private var appliedSubPrefsURL: URL?
    private var subtitlePrefTask: Task<Void, Never>?
    #if os(visionOS)
    /// The UIKit scene of the player window (reported by `WindowSceneProbe`). SwiftUI's
    /// onDisappear is not delivered when the user closes a window with its close button, but
    /// the scene does disconnect — that is what ends playback then.
    weak var windowScene: UIWindowScene? {
        didSet { if windowScene !== oldValue, windowScene != nil { DiagLog.log("player window scene attached", "playback") } }
    }
    private var pausedForBackground = false
    private var sceneObservers: [NSObjectProtocol] = []
    #endif

    var isActive: Bool { item != nil }
    var chapters: [Chapter] { coordinator.playerLayer?.player.chapters ?? [] }

    /// Synchronously known next episode (uses cached lookup for Nuvio).
    func knownNextEpisode(after current: MediaItem, library: LibraryStore) -> MediaItem? {
        if current.source == .nuvio {
            return cachedNextEpisode
        }
        return library.next(after: current)
    }

    /// Resolves the next episode, awaiting Nuvio's bingeGroup lookup when needed.
    func resolveNextEpisode(after current: MediaItem, library: LibraryStore) async -> MediaItem? {
        if current.source == .nuvio {
            if let cached = cachedNextEpisode { return cached }
            let next = await library.nextNuvioEpisode(after: current)
            if self.item?.id == current.id { cachedNextEpisode = next }
            return next
        }
        return library.next(after: current)
    }

    init() {
        coordinator.keepsPlayerWhenViewGoesAway = true
        coordinator.onStateChanged = { [weak self] layer, state in
            Task { @MainActor in self?.handle(state: state, layer: layer) }
        }
        coordinator.onFinish = { [weak self] layer, error in
            guard let error else { return }
            let text = (error as NSError).localizedDescription
            Task { @MainActor in
                guard let self, self.coordinator.playerLayer === layer else { return }
                self.lastError = text
                DiagLog.log("player error: \(error)", "playback")
            }
        }
        #if os(visionOS)
        let nc = NotificationCenter.default
        sceneObservers = [
            nc.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.sceneDisconnected(n.object as? UIWindowScene) }
            },
            nc.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.sceneBackgrounded(n.object as? UIWindowScene) }
            },
            nc.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.sceneForegrounded(n.object as? UIWindowScene) }
            },
        ]
        #endif
    }

    #if os(visionOS)
    private func sceneDisconnected(_ scene: UIWindowScene?) {
        guard let scene, scene === windowScene else { return }
        windowScene = nil
        if detachedForImmersive {
            DiagLog.log("player window scene gone (cinema has the picture)", "playback")
        } else if isActive {
            DiagLog.log("player window closed → ending playback", "playback")
            end()
        }
    }

    private func sceneBackgrounded(_ scene: UIWindowScene?) {
        guard let scene, scene === windowScene, !detachedForImmersive, state.isPlaying else { return }
        pausedForBackground = true
        coordinator.playerLayer?.pause()
        DiagLog.log("player window in background → paused", "playback")
    }

    private func sceneForegrounded(_ scene: UIWindowScene?) {
        guard let scene, scene === windowScene, pausedForBackground else { return }
        pausedForBackground = false
        coordinator.playerLayer?.play()
        DiagLog.log("player window back → resumed", "playback")
    }
    #endif

    /// Start (or keep) playback of `item`. Called whenever a player view appears; the same item
    /// re-appearing after the window was reopened just gets the running session back.
    @discardableResult
    func begin(item: MediaItem, url: URL, library: LibraryStore, leadMs: Int) -> FFmpegSession {
        if let session, self.item?.id == item.id, self.url == url {
            DiagLog.log("resume view for \(item.title) (state \(state))", "playback")
            return session
        }
        session?.stop()
        subtitlePrefTask?.cancel()
        subtitlePrefTask = nil
        appliedAudioPrefsURL = nil
        appliedSubPrefsURL = nil
        stoppedBySleepTimer = false
        cachedNextEpisode = nil
        #if os(visionOS)
        pausedForBackground = false
        #endif
        let s = FFmpegSession(bassLink: BassLinkHolder.shared)
        s.configure(for: item)
        if library.subtitleMode == .off {
            s.options.autoSelectEmbedSubtitle = false
        }
        session = s
        sessionSink = s.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        self.item = item
        self.url = url
        self.library = library
        self.leadMs = leadMs
        s.onReopen = { [weak self] in self?.appliedAudioPrefsURL = nil }
        followLead()
        state = .initialized
        lastError = nil
        s.start(coordinator: coordinator, leadMs: leadMs, item: item, library: library)
        // Reset subtitles synchronously before makeView so fast local/NAS opens cannot hit an
        // async url.didSet wipe after readyToPlay already added external tracks.
        if coordinator.subtitleModel.url != url {
            coordinator.subtitleModel.url = url
            coordinator.subtitleModel.subtitleDelay = 0
        }
        // Create the player here rather than waiting for a SwiftUI view to mount it: in the
        // cinema there is no window, and a view that appears later just adopts this player.
        _ = coordinator.makeView(url: url, options: s.options)
        // Bind frameSink and frame pacing immediately without waiting for the 0.5 s poll timer.
        s.pollNow()
        if item.source == .plex || item.source == .jellyfin {
            Task { [weak self, weak s] in
                let markers = await library.markers(for: item)
                guard let self, let s, self.session === s, !markers.isEmpty else { return }
                s.setMarkers(markers)
                DiagLog.log("loaded \(markers.count) markers for \(item.title)", "player")
            }
        }
        if item.source == .nuvio, item.isEpisode {
            let currentID = item.id
            Task { [weak self] in
                let next = await library.nextNuvioEpisode(after: item)
                guard let self, self.item?.id == currentID else { return }
                self.cachedNextEpisode = next
            }
        }
        DiagLog.log("begin \(item.source.rawValue) · \(item.title)", "playback")
        return s
    }

    /// Apply lead changes (slider, or another audio route with its own lead) to the running film.
    /// Done here and not in the player view, which does not exist while the cinema is open.
    private func followLead() {
        guard leadSink == nil else { return }
        leadSink = BassRouteProfiles.shared.$currentLeadMs.sink { [weak self] ms in
            guard let self, ms != self.leadMs else { return }
            self.leadMs = ms
            self.session?.setLead(ms: ms)
        }
    }

    /// Stop playback and release the player.
    func end() {
        guard item != nil else { return }
        DiagLog.log("end \(item?.title ?? "")", "playback")
        session?.stop()
        coordinator.playerLayer?.stop()
        coordinator.playerLayer = nil
        // The subtitle list is only reset when the URL changes (so it survives the window being
        // re-created after the cinema). Playing the same file again then kept the stopped
        // player's tracks, the menu picked those, and no cues ever appeared. Stopping ends the
        // session, so start the next one from an empty list.
        coordinator.subtitleModel.url = nil
        coordinator.subtitleModel.subtitleDelay = 0
        subtitlePrefTask?.cancel()
        subtitlePrefTask = nil
        appliedAudioPrefsURL = nil
        appliedSubPrefsURL = nil
        stopAfterCurrentItem = false
        stoppedBySleepTimer = false
        cachedNextEpisode = nil
        sessionSink = nil
        session = nil
        item = nil
        url = nil
        state = .initialized
        detachedForImmersive = false
        #if os(visionOS)
        pausedForBackground = false
        #endif
    }

    func togglePlayPause() {
        if state.isPlaying { coordinator.playerLayer?.pause() } else { coordinator.playerLayer?.play() }
    }

    private func handle(state: KSPlayerState, layer: KSPlayerLayer) {
        guard layer === coordinator.playerLayer else { return }   // late news from a player already released
        self.state = state
        DiagLog.log("state \(state)", "playback")
        if state == .playedToTheEnd {
            session?.markFinished()
            if stopAfterCurrentItem {
                stopAfterCurrentItem = false
                stoppedBySleepTimer = true
                layer.pause()
                DiagLog.log("sleep timer: stopped at end of episode", "playback")
                return
            }
            if detachedForImmersive {
                // No player window exists in the cinema, so the window's autoplay cannot run.
                Task { await autoplayNextInCinema() }
            }
        }
        if state == .readyToPlay {
            let a = layer.player.tracks(mediaType: .audio).map { "\($0.trackID):\($0.name)" }
            let s = layer.player.tracks(mediaType: .subtitle).map { "\($0.trackID):\($0.name)" }
            DiagLog.log("tracks audio=\(a) subtitle=\(s) external=\(item?.subtitleURLs.count ?? 0)", "playback")
            // External subtitle files from the server. Added here (not at start) because the
            // coordinator clears its subtitle list asynchronously when the URL is set.
            if let urls = item?.subtitleURLs, !urls.isEmpty {
                coordinator.subtitleModel.addSubtitle(dataSouce: URLSubtitleDataSouce(urls: urls))
            }
            applyPreferredAudio(layer: layer)
            schedulePreferredSubtitles(layer: layer)
        }
    }

    private func applyPreferredAudio(layer: KSPlayerLayer) {
        guard appliedAudioPrefsURL != layer.url,
              let pref = library?.preferredAudioLanguage.trimmingCharacters(in: .whitespacesAndNewlines),
              !pref.isEmpty else { return }
        appliedAudioPrefsURL = layer.url
        let tracks = layer.player.tracks(mediaType: .audio)
        guard !tracks.isEmpty else { return }
        if let current = tracks.first(where: { $0.isEnabled }),
           LanguageMatch.matches(code: current.languageCode, name: current.name, preferred: pref) {
            return
        }
        if let match = tracks.first(where: { LanguageMatch.matches(code: $0.languageCode, name: $0.name, preferred: pref) }) {
            layer.player.select(track: match)
            DiagLog.log("preferred audio '\(pref)' → \(match.trackID):\(match.name)", "playback")
        }
    }

    private func schedulePreferredSubtitles(layer: KSPlayerLayer) {
        guard appliedSubPrefsURL != layer.url else { return }
        subtitlePrefTask?.cancel()
        subtitlePrefTask = Task { [weak self, weak layer] in
            // Wait slightly past KSVideoPlayer.Coordinator's 1.0 s delayed embedded-subtitle attach.
            try? await Task.sleep(for: .milliseconds(1150))
            guard !Task.isCancelled, let self, let layer, self.coordinator.playerLayer === layer else { return }
            self.applyPreferredSubtitles(layer: layer)
        }
    }

    private func applyPreferredSubtitles(layer: KSPlayerLayer) {
        guard appliedSubPrefsURL != layer.url, let library else { return }
        appliedSubPrefsURL = layer.url
        let model = coordinator.subtitleModel
        if let ds = layer.player.subtitleDataSouce {
            model.addSubtitle(dataSouce: ds)
        }
        let pref = library.preferredSubtitleLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        switch library.subtitleMode {
        case .off:
            if model.selectedSubtitleInfo != nil {
                model.selectedSubtitleInfo = nil
                DiagLog.log("preferred subtitles: off", "playback")
            }
        case .forced:
            let forcedTracks = model.subtitleInfos.filter { isForcedSubtitle($0) }
            let match: (any SubtitleInfo)?
            if pref.isEmpty {
                match = forcedTracks.first
            } else {
                match = forcedTracks.first { subtitleMatches($0, preferred: pref) }
            }
            selectSubtitle(match, layer: layer, reason: "forced '\(pref)'")
        case .always:
            let all = model.subtitleInfos
            let nonForced = all.filter { !isForcedSubtitle($0) }
            let match: (any SubtitleInfo)?
            if pref.isEmpty {
                match = nonForced.first ?? all.first
            } else {
                match = nonForced.first(where: { subtitleMatches($0, preferred: pref) })
                    ?? all.first(where: { subtitleMatches($0, preferred: pref) })
            }
            if let match {
                selectSubtitle(match, layer: layer, reason: "always '\(pref)'")
            }
        }
    }

    private func selectSubtitle(_ info: (any SubtitleInfo)?, layer: KSPlayerLayer, reason: String) {
        let model = coordinator.subtitleModel
        if let track = info as? MediaPlayerTrack {
            layer.player.select(track: track)
        }
        model.selectedSubtitleInfo = info
        DiagLog.log("preferred subtitles (\(reason)) → \(info?.name ?? "off")", "playback")
    }

    private func isForcedSubtitle(_ info: any SubtitleInfo) -> Bool {
        let lower = info.name.lowercased()
        if lower.contains("forced") || lower.contains("foreign") || lower.contains("signs") {
            return true
        }
        if let track = info as? FFmpegAssetTrack, track.isImageSubtitle && track.isEnabled {
            return true
        }
        return false
    }

    private func subtitleMatches(_ info: any SubtitleInfo, preferred: String) -> Bool {
        let code = (info as? MediaPlayerTrack)?.languageCode
        return LanguageMatch.matches(code: code, name: info.name, preferred: preferred)
    }

    private func autoplayNextInCinema() async {
        guard let library, let item, library.autoplayNext,
              let next = await resolveNextEpisode(after: item, library: library) else { return }
        DiagLog.log("cinema autoplay → \(next.title)", "playback")
        await switchInCinema(from: item, to: next, library: library)
    }

    /// Manually advance to the next episode while staying inside the cinema screen.
    func playNextInCinema() async {
        guard let library, let item,
              let next = await resolveNextEpisode(after: item, library: library) else { return }
        DiagLog.log("next episode (cinema) → \(next.title)", "playback")
        await switchInCinema(from: item, to: next, library: library)
    }

    private func switchInCinema(from current: MediaItem, to next: MediaItem, library: LibraryStore) async {
        do {
            let resolved = try await library.resolve(next)
            guard detachedForImmersive, self.item?.id == current.id else { return }   // the user moved on meanwhile
            guard let url = library.url(for: resolved) else { DiagLog.log("next episode: no stream URL", "playback"); return }
            let s = begin(item: resolved, url: url, library: library, leadMs: leadMs)
            let stereo = library.effectiveStereo(for: resolved)
            s.setStereo(stereo, immersiveStereo: stereo.isPacked || stereo == .mvcPacked)
            ImmersiveScreenBridge.shared.projection = library.effectiveProjection(for: resolved)
            if resolved.source == .youtube { s.setSponsorSegments(await library.youtube.sponsorSegments(for: resolved)) }
        } catch {
            DiagLog.log("next episode resolve failed: \(error.localizedDescription)", "playback")
        }
    }
}

/// Flexible ISO 639-1 / 639-2 / language-name matcher for preferred audio & subtitle selection.
enum LanguageMatch {
    private static let groups: [[String]] = [
        ["en", "eng", "english"],
        ["es", "spa", "spanish", "espanol", "español", "castilian"],
        ["fr", "fre", "fra", "french", "français", "francais"],
        ["de", "ger", "deu", "german", "deutsch"],
        ["it", "ita", "italian", "italiano"],
        ["pt", "por", "portuguese", "português", "portugues"],
        ["ja", "jpn", "japanese", "日本語"],
        ["ko", "kor", "korean", "한국어"],
        ["zh", "chi", "zho", "cmn", "yue", "chinese", "mandarin", "cantonese"],
        ["ru", "rus", "russian"],
        ["ar", "ara", "arabic"],
        ["hi", "hin", "hindi"],
        ["nl", "dut", "nld", "dutch", "nederlands"],
        ["pl", "pol", "polish", "polski"],
        ["sv", "swe", "swedish", "svenska"],
        ["no", "nor", "nob", "nno", "norwegian"],
        ["da", "dan", "danish", "dansk"],
        ["fi", "fin", "finnish", "suomi"],
        ["tr", "tur", "turkish", "türkçe"],
        ["th", "tha", "thai"],
        ["vi", "vie", "vietnamese"],
        ["uk", "ukr", "ukrainian"],
        ["cs", "cze", "ces", "czech"],
        ["el", "gre", "ell", "greek"],
        ["he", "heb", "hebrew"],
        ["id", "ind", "indonesian"],
        ["ms", "may", "msa", "malay"],
        ["ro", "rum", "ron", "romanian"],
        ["hu", "hun", "hungarian"],
    ]

    static func aliases(for raw: String) -> Set<String> {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !norm.isEmpty else { return [] }
        var set: Set<String> = [norm]
        let base = norm.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? norm
        set.insert(base)
        for group in groups where group.contains(norm) || group.contains(base) {
            set.formUnion(group)
        }
        if let localized = Locale(identifier: "en").localizedString(forLanguageCode: base)?.lowercased() {
            set.insert(localized)
        }
        return set
    }

    static func matches(code: String?, name: String, preferred: String) -> Bool {
        let want = aliases(for: preferred)
        guard !want.isEmpty else { return false }
        if let code, !code.isEmpty {
            let codeAliases = aliases(for: code)
            if !want.isDisjoint(with: codeAliases) { return true }
            // A language we know, and not the wanted one: the name can only mislead.
            if groups.contains(where: { !codeAliases.isDisjoint(with: $0) }) { return false }
        }
        let lowerName = name.lowercased()
        let tokens = Set(lowerName.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        for alias in want {
            if alias.count > 3 || !alias.allSatisfy(\.isASCII) {
                if lowerName.contains(alias) { return true }
            } else if alias.count == 3 {
                // Whole words only: "ita" is in "digital", "spa" in "spatial".
                if tokens.contains(alias) { return true }
            } else if tokens.count <= 2, tokens.contains(alias) {
                // Two-letter codes are also everyday words ("it", "no", "he"): short names only.
                return true
            }
        }
        return false
    }
}
