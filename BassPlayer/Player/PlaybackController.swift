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
    private var sessionSink: AnyCancellable?
    private weak var library: LibraryStore?
    private var leadMs = 0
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

    init() {
        coordinator.keepsPlayerWhenViewGoesAway = true
        coordinator.onStateChanged = { [weak self] layer, state in
            Task { @MainActor in self?.handle(state: state, layer: layer) }
        }
        coordinator.onFinish = { [weak self] _, error in
            guard let error else { return }
            let text = (error as NSError).localizedDescription
            Task { @MainActor in
                self?.lastError = text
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
        let s = FFmpegSession(bassLink: BassLinkHolder.shared)
        s.configure(for: item)
        session = s
        sessionSink = s.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        self.item = item
        self.url = url
        self.library = library
        self.leadMs = leadMs
        state = .initialized
        lastError = nil
        s.start(coordinator: coordinator, leadMs: leadMs, item: item, library: library)
        // Reset subtitles synchronously before makeView so fast local/NAS opens cannot hit an
        // async url.didSet wipe after readyToPlay already added external tracks.
        if coordinator.subtitleModel.url != url {
            coordinator.subtitleModel.url = url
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
        DiagLog.log("begin \(item.source.rawValue) · \(item.title)", "playback")
        return s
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
        self.state = state
        DiagLog.log("state \(state)", "playback")
        if state == .playedToTheEnd {
            session?.markFinished()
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
        }
    }

    private func autoplayNextInCinema() async {
        guard let library, let item, library.autoplayNext, let next = library.next(after: item) else { return }
        DiagLog.log("cinema autoplay → \(next.title)", "playback")
        await switchInCinema(from: item, to: next, library: library)
    }

    /// Manually advance to the next episode while staying inside the cinema screen.
    func playNextInCinema() async {
        guard let library, let item, let next = library.next(after: item) else { return }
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
