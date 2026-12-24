import Foundation
import SwiftUI
import AVFoundation
import CoreMedia
import KSPlayer

/// Remote Play: the consoles, pairing, and the one live stream. App-wide (the stream outlives
/// its window, like `PlaybackController`, so the cinema can take over the picture).
@MainActor
final class RemotePlayController: ObservableObject {
    static let shared = RemotePlayController()

    enum StreamState: Equatable {
        case idle
        case waking
        case connecting
        case streaming
        case failed(String)

        var isActive: Bool { self == .waking || self == .connecting || self == .streaming }
    }

    @Published private(set) var consoles: [PSConsole] = []
    @Published var settings: RemotePlaySettings {
        didSet {
            saveSettings()
            input.touchesEnabled = settings.touchpadTouches
            input.triggerEffectsEnabled = settings.dualSenseEffects
        }
    }
    /// Last account ID typed or received, offered for the next pairing.
    @Published var accountIDText: String { didSet { UserDefaults.standard.set(accountIDText, forKey: "rp.accountID") } }
    @Published private(set) var hostStates: [UUID: Chiaki.HostState] = [:]
    @Published private(set) var probing: Set<UUID> = []

    @Published private(set) var state: StreamState = .idle
    @Published private(set) var activeConsole: PSConsole?
    @Published private(set) var controllerName: String?
    @Published private(set) var controllerBatteryPercent: Int?
    @Published private(set) var controllerLowBattery = false
    @Published var showStats: Bool { didSet { UserDefaults.standard.set(showStats, forKey: "rp.showStats") } }
    @Published var combosEnabled: Bool {
        didSet {
            UserDefaults.standard.set(combosEnabled, forKey: "rp.combos")
            input.combosEnabled = combosEnabled
        }
    }
    @Published var rumbleStrength: Double {
        didSet {
            UserDefaults.standard.set(rumbleStrength, forKey: "rp.rumbleStrength")
            input.rumbleStrength = Float(rumbleStrength)
        }
    }
    @Published var triggerStrength: Double {
        didSet {
            UserDefaults.standard.set(triggerStrength, forKey: "rp.triggerStrength")
            input.triggerStrength = Float(triggerStrength)
        }
    }
    @Published var separateSubLevel: Bool {
        didSet {
            UserDefaults.standard.set(separateSubLevel, forKey: "rp.separateSubLevel")
            if state.isActive {
                if separateSubLevel { applyGamingSubIfNeeded() } else { restoreMovieSubIfNeeded() }
            }
        }
    }
    @Published var gamingSubLevelDb: Double {
        didSet {
            let clamped = max(-12.0, min(12.0, gamingSubLevelDb.isFinite ? gamingSubLevelDb : 0))
            if gamingSubLevelDb != clamped { gamingSubLevelDb = clamped }
            UserDefaults.standard.set(clamped, forKey: "rp.subLevelDb")
            if savedMovieSub != nil { BassLinkHolder.shared?.levelDb = clamped }
        }
    }
    @Published var gamingSubMuted: Bool {
        didSet {
            UserDefaults.standard.set(gamingSubMuted, forKey: "rp.subMuted")
            if savedMovieSub != nil { BassLinkHolder.shared?.muted = gamingSubMuted }
        }
    }
    @Published var loginPinRequest: LoginPinRequest?
    /// True while the stream is shown on the cinema screen instead of its window.
    @Published var cinemaShowing = false
    /// Invoked on MainActor when the DualSense L3+R3 combo triggers a cinema screen recentre.
    var onRecentreCinema: (() -> Void)?
    /// Fast-changing numbers live in their own object so only the stats label redraws.
    let stats = RemotePlayStats()

    struct LoginPinRequest: Identifiable { let id = UUID(); let incorrect: Bool }

    #if os(visionOS)
    @Published private(set) var openStreamScenes: Set<String> = []
    var hasOpenStreamWindow: Bool { !openStreamScenes.isEmpty }
    #endif
    private var session: ChiakiSession?
    private var decoder: RemotePlayVideoDecoder?
    private var audio: RemotePlayAudio?
    private let input = RemotePlayInput()
    let frameSink = RemotePlayFrameSink()
    private var statsTimer: Timer?
    private var connectTask: Task<Void, Never>?
    private var savedMovieSub: (levelDb: Double, muted: Bool)?

    private init() {
        let d = UserDefaults.standard
        if let data = d.data(forKey: "rp.settings"), let s = try? JSONDecoder().decode(RemotePlaySettings.self, from: data) {
            settings = s
        } else {
            settings = RemotePlaySettings()
        }
        accountIDText = d.string(forKey: "rp.accountID") ?? ""
        showStats = d.bool(forKey: "rp.showStats")
        combosEnabled = d.object(forKey: "rp.combos") as? Bool ?? true
        rumbleStrength = d.object(forKey: "rp.rumbleStrength") as? Double ?? 1.0
        triggerStrength = d.object(forKey: "rp.triggerStrength") as? Double ?? 1.0
        separateSubLevel = d.bool(forKey: "rp.separateSubLevel")
        let savedGamingSub = d.object(forKey: "rp.subLevelDb") as? Double ?? 0
        gamingSubLevelDb = max(-12.0, min(12.0, savedGamingSub.isFinite ? savedGamingSub : 0))
        gamingSubMuted = d.bool(forKey: "rp.subMuted")
        consoles = RemotePlayVault.load()
        if DemoData.isEnabled, consoles.isEmpty {
            consoles = [PSConsole(name: "PS5", host: "192.168.0.50", isPS5: true, nickname: "PS5-Living-Room",
                                  registKey: Data(repeating: 0x30, count: 16), rpKey: Data(repeating: 1, count: 16),
                                  mac: nil, accountID: Data(repeating: 2, count: 8)),
                        PSConsole(name: "Bedroom", host: "192.168.0.51", isPS5: true)]
            hostStates[consoles[0].id] = .ready
            hostStates[consoles[1].id] = .standby
        }
        input.touchesEnabled = settings.touchpadTouches
        input.triggerEffectsEnabled = settings.dualSenseEffects
        input.combosEnabled = combosEnabled
        input.rumbleStrength = Float(rumbleStrength)
        input.triggerStrength = Float(triggerStrength)
        input.onControllerChange = { [weak self] name in
            Task { @MainActor in self?.controllerName = name }
        }
        input.onRecentre = { [weak self] in
            Task { @MainActor in self?.onRecentreCinema?() }
        }
        input.onBatteryChange = { [weak self] percent, isLow in
            Task { @MainActor in
                self?.controllerBatteryPercent = percent
                self?.controllerLowBattery = isLow
            }
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "rp.settings") }
    }

    // MARK: - Consoles

    @discardableResult
    func addConsole(host: String, isPS5: Bool) -> PSConsole {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = PSConsole(name: isPS5 ? "PS5 at \(h)" : "PS4 at \(h)", host: h, isPS5: isPS5)
        consoles.append(c)
        persist()
        refresh(c)
        return c
    }

    func update(_ console: PSConsole) {
        guard let i = consoles.firstIndex(where: { $0.id == console.id }) else { return }
        consoles[i] = console
        persist()
    }

    func remove(_ console: PSConsole) {
        if activeConsole?.id == console.id {
            disconnect()
            activeConsole = nil
        }
        consoles.removeAll { $0.id == console.id }
        hostStates[console.id] = nil
        persist()
    }

    func console(_ id: UUID) -> PSConsole? { consoles.first { $0.id == id } }

    private func persist() {
        guard !DemoData.isEnabled else { return }
        RemotePlayVault.save(consoles)
    }

    /// Asks every console (or one) whether it is on, in rest mode or not answering.
    func refresh(_ only: PSConsole? = nil) {
        guard !DemoData.isEnabled else { return }
        for c in only.map({ [$0] }) ?? consoles where !probing.contains(c.id) {
            probing.insert(c.id)
            let host = c.host
            Task.detached(priority: .utility) {
                let r = Chiaki.probe(host: host)
                await MainActor.run {
                    self.probing.remove(c.id)
                    guard var updated = self.console(c.id) else { return }
                    self.hostStates[c.id] = r?.state
                    if let r {
                        var changed = false
                        if r.isPS5 != updated.isPS5 { updated.isPS5 = r.isPS5; changed = true }
                        if let n = r.name, updated.nickname == nil, !updated.isRenamed, updated.name != n { updated.name = n; changed = true }
                        if changed { self.update(updated) }
                    }
                }
            }
        }
    }

    // MARK: - Pairing

    /// Pairs with the console. `pin` may contain spaces.
    func pair(_ console: PSConsole, pin: String, accountID: Data) async throws {
        let digits = pin.filter(\.isNumber)
        guard digits.count == 8, let pinValue = UInt32(digits) else {
            throw PayloadPairing.Failure(errorDescription: "The PIN has 8 digits")
        }
        guard accountID.count == 8 else {
            throw PayloadPairing.Failure(errorDescription: "The account ID isn't valid (8 bytes: base64, 16 hex digits or the number)")
        }
        DiagLog.log("pairing with \(console.host) (\(console.isPS5 ? "PS5" : "PS4"))", "rp")
        let result: ChiakiRegistration.Result = try await withCheckedThrowingContinuation { cont in
            let box = PairingBox()
            let reg = ChiakiRegistration(host: console.host, isPS5: console.isPS5, accountID: accountID, pin: pinValue) { r in
                box.finish { cont.resume(with: r) }
            }
            guard let reg else {
                box.finish {
                    cont.resume(throwing: PayloadPairing.Failure(errorDescription: "Couldn't start pairing (is the address right?)"))
                }
                return
            }
            // Safety net: the console answers within seconds or not at all.
            let timeout = DispatchWorkItem {
                box.finish {
                    cont.resume(throwing: PayloadPairing.Failure(errorDescription: "The console didn't answer the pairing request"))
                }
            }
            if box.set(registration: reg, timeout: timeout) {
                DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: timeout)
            }
        }
        var c = self.console(console.id) ?? console
        c.registKey = result.registKey
        c.rpKey = result.rpKey
        c.mac = result.mac
        c.accountID = accountID
        c.isPS5 = result.isPS5 || c.isPS5
        if !result.nickname.isEmpty { c.nickname = result.nickname }
        update(c)
        accountIDText = PSNAccountID.base64(accountID)
        DiagLog.log("paired with \(c.displayName)", "rp")
        refresh(c)
    }

    // MARK: - Streaming

    func connect(_ console: PSConsole) {
        guard !state.isActive else { return }
        guard console.isPaired else { state = .failed("Pair this console first"); return }
        cinemaShowing = false
        frameSink.setCinema(false)
        activeConsole = console
        stats.reset()
        state = .waking   // shown at once by the stream window that opens next
        connectTask = Task { await self.run(console) }
    }

    private func run(_ console: PSConsole) async {
        // Wake it first if it is in rest mode (or we don't know). `connect` has set `.waking`; once
        // cancelled, leave `state` alone: `disconnect` reset it and a new attempt may own it.
        let host = console.host
        var probe = await Task.detached { Chiaki.probe(host: host) }.value
        if Task.isCancelled { return }   // don't wake a console nobody is waiting for
        if probe?.state != .ready {
            DiagLog.log("waking \(console.displayName) (state \(String(describing: probe?.state)))", "rp")
            if let e = await Task.detached(operation: { Chiaki.wake(console) }).value {
                DiagLog.log("wake-up failed: \(e)", "rp")
            }
            for _ in 0..<40 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                probe = await Task.detached { Chiaki.probe(host: host, timeoutMs: 800) }.value
                if probe?.state == .ready { break }
            }
            if Task.isCancelled { return }
            guard probe?.state == .ready else {
                state = .failed("The console didn't wake up. Is it on the same network and set to allow Remote Play from rest mode?")
                return
            }
            // A freshly woken PS5 needs a moment before it accepts a session.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        if Task.isCancelled { return }
        state = .connecting
        hostStates[console.id] = .ready

        let decoder = RemotePlayVideoDecoder(hevc: settings.codec != .h264)
        let audio = RemotePlayAudio(bassLink: BassLinkHolder.shared)
        let session = ChiakiSession()
        let sink = frameSink
        // 4K upscaling (MetalFX spatial, SDR and HDR) with the picture controls applied in the
        // same pass. With upscaling off or unavailable the picture controls still apply, at
        // native resolution. MetalFX needs visionOS 1 / tvOS 27.2.
        var upscale: (CVPixelBuffer) -> CVPixelBuffer? = { _ in nil }
        #if canImport(MetalFX)
        if settings.upscale4K, #available(visionOS 1.0, tvOS 27.2, iOS 16.0, macOS 13.0, *) {
            let upscaler = RemotePlayUpscaler()
            upscale = { upscaler?.upscale($0) }
            DiagLog.log("4K upscaling requested; upscaler built=\(upscaler != nil)", "rp")
        } else {
            DiagLog.log("4K upscaling off (on=\(settings.upscale4K))", "rp")
        }
        #else
        DiagLog.log("4K upscaling unavailable (no MetalFX in this SDK)", "rp")
        #endif
        let picture = PictureProcessor(label: "remote play")
        decoder.onFrame = { pb, time in
            let frame = upscale(pb) ?? picture.process(pb, PictureAdjustments.shared.current) ?? pb
            sink.push(frame, time: time)
        }
        session.onVideo = { buf, lost, recovered in decoder.decode(buf, framesLost: lost, recovered: recovered) }
        session.onAudioFormat = { ch, rate in audio.configure(channels: ch, sampleRate: rate) }
        session.onAudio = { pcm, frames in audio.push(pcm, frames: frames) }
        session.onEvent = { [weak self, weak session] e in
            Task { @MainActor in
                guard let self, let session, self.session === session else { return }
                self.handle(e)
            }
        }
        self.decoder = decoder
        self.audio = audio
        self.session = session
        input.motionEnabled = settings.motion
        input.triggerEffectsEnabled = settings.dualSenseEffects
        input.touchesEnabled = settings.touchpadTouches
        input.combosEnabled = combosEnabled
        input.rumbleStrength = Float(rumbleStrength)
        input.triggerStrength = Float(triggerStrength)

        let config = ChiakiSession.Config(console: console, settings: settings)
        do {
            try await Task.detached { try session.start(config) }.value
        } catch {
            if Task.isCancelled || error is CancellationError {
                if self.session === session {
                    teardown()
                    state = .idle
                }
                return
            }
            if self.session === session {
                teardown()
                state = .failed(error.localizedDescription)
            }
            return
        }
        if Task.isCancelled {
            if self.session === session {
                teardown()
                state = .idle
            }
            return
        }
        guard self.session === session else { return }
        input.start(session: session)
        if let link = BassLinkHolder.shared, link.state == .off { link.start() }
        applyGamingSubIfNeeded()
        startStatsTimer()
        DiagLog.log("session started with \(console.displayName): \(settings.resolution.label) \(settings.fps60 ? 60 : 30) fps \(settings.codec.label)", "rp")
    }

    private func handle(_ e: ChiakiSession.Event) {
        switch e {
        case .connected:
            state = .streaming
            applyGamingSubIfNeeded()
            DiagLog.log("streaming", "rp")
        case .loginPinRequested(let incorrect):
            loginPinRequest = LoginPinRequest(incorrect: incorrect)
        case .quit(let text, let isError):
            DiagLog.log("session ended: \(text)", "rp")
            teardown()
            state = isError ? .failed(text) : .idle
        case .rumble(let l, let r):
            input.rumble(left: l, right: r)
        case .triggerEffects(let lt, let l, let rt, let r):
            input.triggerEffects(leftType: lt, left: l, rightType: rt, right: r)
        case .led:
            break
        case .nickname(let name):
            if var c = activeConsole, c.nickname == nil { c.nickname = name; update(c); activeConsole = c }
        }
    }

    func submitLoginPin(_ pin: String) {
        loginPinRequest = nil
        session?.setLoginPin(pin)
    }

    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        cinemaShowing = false
        frameSink.setCinema(false)
        teardown()
        restoreMovieSubIfNeeded()
        state = .idle
    }

    func sleepConsole() {
        session?.sleepConsole()
    }

    /// Sends the sleep command, waits briefly so it transmits, then disconnects cleanly.
    func disconnectAndSleep() async {
        sleepConsole()
        try? await Task.sleep(nanoseconds: 400_000_000)
        disconnect()
    }

    /// Send a momentary PS-button press (short tap, or long hold for Control Center / power menu).
    /// visionOS reserves the controller's own PS/Home button for its system menu.
    func pressPS(long: Bool = false) {
        input.pulsePS(long: long)
    }

    func swipeTouchpad(_ direction: TouchpadSwipeDirection) {
        input.swipeTouchpad(direction: direction)
    }

    func requestKeyframe() {
        session?.requestKeyframe()
    }

    private static let movieSubKey = "rp.movieSubLevelDb"

    /// The app went away in the middle of a game, so the films' sub level was never put back.
    /// Called once at launch.
    static func restoreMovieSubAfterInterruptedGame(_ link: BassLink) {
        guard let level = UserDefaults.standard.object(forKey: movieSubKey) as? Double else { return }
        UserDefaults.standard.removeObject(forKey: movieSubKey)
        link.levelDb = level
    }

    private func applyGamingSubIfNeeded() {
        guard separateSubLevel, savedMovieSub == nil, let link = BassLinkHolder.shared else { return }
        savedMovieSub = (link.levelDb, link.muted)
        UserDefaults.standard.set(link.levelDb, forKey: Self.movieSubKey)
        link.levelDb = gamingSubLevelDb
        link.muted = gamingSubMuted
        DiagLog.log("applied gaming sub preset: \(BassLink.levelLabel(gamingSubLevelDb)), muted=\(gamingSubMuted)", "rp")
    }

    private func restoreMovieSubIfNeeded() {
        guard let saved = savedMovieSub else { return }
        savedMovieSub = nil
        UserDefaults.standard.removeObject(forKey: Self.movieSubKey)
        if let link = BassLinkHolder.shared {
            link.levelDb = saved.levelDb
            link.muted = saved.muted
            DiagLog.log("restored movie sub level: \(BassLink.levelLabel(saved.levelDb)), muted=\(saved.muted)", "rp")
        }
    }

    private func teardown() {
        statsTimer?.invalidate()
        statsTimer = nil
        input.stop()
        controllerBatteryPercent = nil
        controllerLowBattery = false
        loginPinRequest = nil
        restoreMovieSubIfNeeded()
        let session = self.session
        let audio = self.audio
        let decoder = self.decoder
        self.session = nil
        self.audio = nil
        self.decoder = nil
        frameSink.clear()
        // rp_session_free joins chiaki's threads; never on the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            session?.stop()
            audio?.stop()
            decoder?.invalidate()
            _ = session
        }
    }

    private var lastDecoded = 0
    private var lastStatsLog = Date()

    private func startStatsTimer() {
        statsTimer?.invalidate()
        lastDecoded = 0
        lastStatsLog = Date()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickStats() }
        }
    }

    private func tickStats() {
        input.refreshBattery()
        guard let decoder = self.decoder else { return }
        let s = decoder.stats
        let fps = s.decoded - lastDecoded
        lastDecoded = s.decoded
        let audioStats = self.audio?.statsSnapshot() ?? (bufferedMs: 0, underruns: 0, trims: 0)
        self.stats.update(fps: fps, stats: s, audioMs: Double(audioStats.bufferedMs),
                          underruns: audioStats.underruns, codec: s.codec.rawValue)
        if Date().timeIntervalSince(lastStatsLog) >= 10 {
            lastStatsLog = Date()
            DiagLog.log("stream: \(s.width)x\(s.height) \(s.codec.rawValue)\(s.hdr ? " HDR" : "") \(fps) fps · decoded \(s.decoded) failed \(s.failed) lost \(s.lost) · audio \(audioStats.bufferedMs) ms, \(audioStats.underruns) underruns, \(audioStats.trims) trims · cinema \(self.frameSink.cinemaFrames)", "rp")
        }
    }

    // MARK: - Cinema

    #if os(visionOS)
    func registerStreamScene(_ id: String) {
        openStreamScenes.insert(id)
    }

    func unregisterStreamScene(_ id: String) {
        openStreamScenes.remove(id)
        if openStreamScenes.isEmpty, !cinemaShowing {
            DiagLog.log("stream window closed; ending the session", "rp")
            disconnect()
        }
    }

    /// The cinema closed while a stream is running: bring the stream window back.
    func noteCinemaClosed(openWindow: OpenWindowAction) {
        guard cinemaShowing else { return }
        cinemaShowing = false
        frameSink.setCinema(false)
        if state.isActive, !hasOpenStreamWindow { openWindow(id: RemotePlayWindow.id) }
    }
    #endif
}

/// Thread-safe one-shot coordinator for a `ChiakiRegistration` and its timeout work item.
private final class PairingBox: @unchecked Sendable {
    private let lock = NSLock()
    private let once = OnceBox()
    private var registration: ChiakiRegistration?
    private var timeoutWork: DispatchWorkItem?
    private var finished = false

    func set(registration: ChiakiRegistration, timeout: DispatchWorkItem) -> Bool {
        lock.lock()
        if finished {
            lock.unlock()
            timeout.cancel()
            DispatchQueue.global().async { registration.cancel() }
            return false
        }
        self.registration = registration
        self.timeoutWork = timeout
        lock.unlock()
        return true
    }

    func finish(_ body: () -> Void) {
        guard once.take() else { return }
        lock.lock()
        finished = true
        let reg = registration
        registration = nil
        let work = timeoutWork
        timeoutWork = nil
        lock.unlock()
        work?.cancel()
        body()
        if let reg {
            DispatchQueue.global().async { reg.cancel() }
        }
    }
}

/// One-shot flag for continuations that several callbacks race to resume.
final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Numbers for the stream overlay, published once a second.
@MainActor
final class RemotePlayStats: ObservableObject {
    @Published private(set) var fps = 0
    @Published private(set) var size = ""
    @Published private(set) var failed = 0
    @Published private(set) var lost = 0
    @Published private(set) var audioMs = 0
    @Published private(set) var underruns = 0

    func reset() { fps = 0; size = ""; failed = 0; lost = 0; audioMs = 0; underruns = 0 }

    func update(fps: Int, stats s: RemotePlayVideoDecoder.Stats, audioMs: Double, underruns: Int, codec: String) {
        self.fps = fps
        let sz = s.width > 0 ? "\(s.width)×\(s.height) \(codec)\(s.hdr ? " HDR" : "")" : codec
        if size != sz { size = sz }
        if failed != s.failed { failed = s.failed }
        if lost != s.lost { lost = s.lost }
        self.audioMs = Int(audioMs)
        if self.underruns != underruns { self.underruns = underruns }
    }
}

/// Where decoded frames go: the stream window's display layer (any thread) and, while it is
/// open, the cinema screen (main thread, newest frame only).
final class RemotePlayFrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private weak var layer: AVSampleBufferDisplayLayer?
    private var format: CMVideoFormatDescription?
    private var formatKey = ""
    private var pendingCinema: (CVPixelBuffer, CMTime)?
    private var cinemaScheduled = false
    private(set) var cinemaFrames = 0
    private var cinemaActive = false

    /// While the cinema shows the stream, frames go there instead of the window's layer.
    func setCinema(_ on: Bool) {
        lock.lock(); cinemaActive = on; if !on { pendingCinema = nil }; lock.unlock()
    }

    func attach(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock(); self.layer = layer; lock.unlock()
    }

    func detach(_ layer: AVSampleBufferDisplayLayer) {
        lock.lock(); if self.layer === layer { self.layer = nil }; lock.unlock()
    }

    func clear() {
        lock.lock()
        let l = layer
        pendingCinema = nil
        format = nil
        formatKey = ""
        lock.unlock()
        DispatchQueue.main.async { l?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil) }
    }

    func push(_ pb: CVPixelBuffer, time: CMTime) {
        lock.lock()
        let l = layer
        let cinema = cinemaActive
        var schedule = false
        if cinema {
            pendingCinema = (pb, time)
            if !cinemaScheduled { cinemaScheduled = true; schedule = true }
        }
        lock.unlock()

        if let l, !cinema, let sample = makeSample(pb, time: time) {
            let r = l.sampleBufferRenderer
            if r.status == .failed { r.flush() }
            r.enqueue(sample)
        }
        if schedule {
            DispatchQueue.main.async { [weak self] in self?.deliverCinema() }
        }
    }

    /// Main queue only.
    private func deliverCinema() {
        lock.lock()
        let f = pendingCinema
        pendingCinema = nil
        cinemaScheduled = false
        lock.unlock()
        guard let f, let push = ImmersiveScreenBridge.shared.pushFrame else { return }
        push(f.0, f.1, nil)
        cinemaFrames += 1
    }

    private func makeSample(_ pb: CVPixelBuffer, time: CMTime) -> CMSampleBuffer? {
        let transfer = CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String ?? ""
        let primaries = CVBufferCopyAttachment(pb, kCVImageBufferColorPrimariesKey, nil) as? String ?? ""
        let key = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))-\(CVPixelBufferGetPixelFormatType(pb))-\(primaries)-\(transfer)"
        let desc: CMVideoFormatDescription?
        lock.lock()
        if format == nil || key != formatKey {
            format = try? CMVideoFormatDescription(imageBuffer: pb)
            formatKey = key
        }
        desc = format
        lock.unlock()
        guard let desc else { return nil }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        guard let sample = try? CMSampleBuffer(imageBuffer: pb, formatDescription: desc, sampleTiming: timing) else { return nil }
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }
}

enum RemotePlayWindow {
    static let id = "remoteplay"
}
