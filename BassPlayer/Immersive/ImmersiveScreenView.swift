#if os(visionOS)
import SwiftUI
import RealityKit
import AVFoundation
import ARKit
import GameController
import UIKit
import KSPlayer

/// The cinema: a black void with a very large screen and nothing else. While it is open the
/// player window is dismissed (playback lives in `LibraryStore.playback`, not in the window);
/// a floating glass control panel under the screen appears on tap and fades while playing;
/// subtitles float just below the picture. Leaving the cinema brings the window back.
///
/// Rendering: the active player pushes every decoded frame through `ImmersiveScreenBridge`
/// into an `ImmersiveFrameFeed`, whose `AVSampleBufferVideoRenderer` backs a RealityKit
/// `VideoMaterial` on the screen mesh (flat / curved / VR sphere). Side-by-side and over-under
/// 3D is declared on the frames themselves (Apple Projected Media Profile view packing), so the
/// system renders one eye per lens. MV-HEVC via the AVPlayer backend uses RealityKit's own
/// `VideoPlayerComponent`.
struct ImmersiveScreenView: View {
    @EnvironmentObject private var model: ImmersiveScreenModel
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @ObservedObject private var subStyle = SubtitleAppearance.shared
    @State private var screen = ModelEntity()
    @State private var halo = ModelEntity()
    @State private var videoEntity = Entity()
    @State private var root = Entity()
    @State private var dome = ModelEntity()
    @State private var tapCatcher = ModelEntity()
    /// Head-relative anchor for the control panel (yaw only), ~1.3 m in front, below eye level.
    @State private var hud = Entity()
    @State private var state = ScreenState()
    @State private var dragStart: SIMD3<Float>?
    @State private var scaleStart: Double?
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var recentreCountdown: Int? = nil
    @State private var recentreTask: Task<Void, Never>?

    /// Mutable bookkeeping shared with the RealityKit update closure.
    final class ScreenState {
        var feed: ImmersiveFrameFeed?
        var material: VideoMaterial?
        var lastMeshKey = ""
        var lastHaloKey = ""
        var lastDomeDim: Double = -1
        var lastProjection: ScreenProjection = .flat
        var arSession: ARKitSession?
        var worldTracking: WorldTrackingProvider?
        var arTask: Task<Void, Never>?
        var avPlayerBound: AVPlayer?
        var lastStatusLog = Date.distantPast
        var controls: Entity?
        var subtitles: Entity?
        var prompts: Entity?
        var lastAspectLog = ""

        // Ambient edge glow smoothing
        var currentAmbientColor = SIMD3<Float>(0.04, 0.04, 0.06)
        var lastAppliedAmbientColor = SIMD3<Float>(-1, -1, -1)
        var lastAppliedAmbientGlow: Double = -1

        // Smooth recentre interpolation
        var animStart: CFTimeInterval = 0
        var animDuration: CFTimeInterval = 0
        var animFromPos: SIMD3<Float> = .zero
        var animFromOri = simd_quatf(angle: 0, axis: [0, 1, 0])
        /// Tilt and height the last recentre set itself; only other values cancel its animation.
        var recentredTilt: Double?
        var recentredHeight: Double?
    }

    /// Marks the entities a tap on which shows/hides the panel (not the panel itself).
    struct TapToggleComponent: Component {}

    private static let controlsID = "controls"
    private static let subtitlesID = "subtitles"
    private static let promptsID = "prompts"
    /// SwiftUI points per metre for RealityView attachments at scale 1.
    private static let pointsPerMetre: Float = 1360

    var body: some View {
        RealityView { content, attachments in
            TapToggleComponent.registerComponent()
            // Black dome around the viewer. Radius is far beyond the visible/rendered area so
            // there is no horizon, seam or edge fall-off anywhere in either lens, whatever the
            // immersion style. Negative X scale turns the sphere inside-out so we see its inner face.
            dome.model = ModelComponent(mesh: .generateSphere(radius: 200), materials: [UnlitMaterial(color: .black)])
            dome.scale = [-1, 1, 1]
            content.add(dome)
            halo.position = [0, 0, -0.05]
            halo.isEnabled = false
            root.addChild(halo)
            root.addChild(screen)
            root.addChild(videoEntity)
            // Invisible wall behind the screen so a tap anywhere around it toggles the controls.
            tapCatcher.components.set(InputTargetComponent())
            tapCatcher.components.set(CollisionComponent(shapes: [.generateBox(width: 60, height: 40, depth: 0.05)]))
            tapCatcher.components.set(TapToggleComponent())
            tapCatcher.position = [0, 0, -1.5]
            root.addChild(tapCatcher)
            content.add(root)
            content.add(hud)

            if let feed = ImmersiveFrameFeed() {
                state.feed = feed
                state.material = VideoMaterial(videoRenderer: feed.renderer)
                DiagLog.log("video material created", "immersive")
            } else {
                DiagLog.log("no Metal device; cinema screen cannot render", "immersive")
            }
            applyMesh(force: true)
            applyTransform()
            screen.components.set(InputTargetComponent())
            screen.components.set(TapToggleComponent())
            bindBridge()

            if let controls = attachments.entity(for: Self.controlsID) {
                state.controls = controls
                hud.addChild(controls)
            }
            if let subs = attachments.entity(for: Self.subtitlesID) {
                state.subtitles = subs
                root.addChild(subs)
            }
            if let prompts = attachments.entity(for: Self.promptsID) {
                state.prompts = prompts
                hud.addChild(prompts)
            }
            placeAttachments()

            // Head tracking for recentre; the device anchor needs no user permission.
            state.arTask?.cancel()
            state.arTask = Task { @MainActor in
                let session = ARKitSession()
                let world = WorldTrackingProvider()
                do {
                    try await session.run([world])
                    if Task.isCancelled {
                        session.stop()
                        return
                    }
                    state.arSession = session
                    state.worldTracking = world
                    // The device anchor is nil until tracking is actually running.
                    for attempt in 1...30 {
                        try? await Task.sleep(for: .milliseconds(150))
                        guard !Task.isCancelled else { return }
                        if recentre(animated: false) { DiagLog.log("initial recentre after \(attempt) tries", "immersive"); break }
                        if attempt == 30 { DiagLog.log("no device anchor after 4.5 s; screen left at the space origin", "immersive") }
                    }
                } catch {
                    DiagLog.log("world tracking unavailable (\(error))", "immersive")
                }
            }

            _ = content.subscribe(to: SceneEvents.Update.self) { _ in
                MainActor.assumeIsolated { frameTick() }
            }
        } update: { _, _ in
            applyMesh(force: false)
            applyTransform()
            applyDome()
            placeAttachments()
            state.controls?.isEnabled = showControls || recentreCountdown != nil
            let hasPrompt: Bool = {
                guard !showControls, !model.isLocked, let item = playback.item, let session = playback.session else { return false }
                return session.activeIntroEnd != nil || (session.inCreditsOrEnding && playback.knownNextEpisode(after: item, library: library) != nil)
            }()
            state.prompts?.isEnabled = hasPrompt
        } attachments: {
            Attachment(id: Self.controlsID) {
                if let count = recentreCountdown {
                    Label("Recentering in \(count)s…", systemImage: "scope")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 22).padding(.vertical, 14)
                        .glassBackgroundEffect()
                } else if model.isLocked {
                    Button {
                        model.isLocked = false
                        scheduleHide()
                    } label: {
                        Label("Unlock screen", systemImage: "lock.open.fill")
                            .font(.headline)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(14)
                    .glassBackgroundEffect()
                } else {
                    ImmersiveControlPanel(
                        debugLine: model.showDiagnosticsInCinema ? debugLine : "",
                        onInteract: { scheduleHide() },
                        onLock: {
                            model.isLocked = true
                            showControls = false
                            hideTask?.cancel()
                        }
                    )
                }
            }
            Attachment(id: Self.subtitlesID) {
                SubtitleOverlay(model: playback.coordinator.subtitleModel, base: 30, applyVerticalOffset: false)
                    .frame(width: 1800, height: 360, alignment: .bottom)
            }
            Attachment(id: Self.promptsID) {
                if let item = playback.item, let session = playback.session {
                    PlaybackPromptPill(item: item, session: session) {
                        Task { await playback.playNextInCinema() }
                    }
                }
            }
        }
        .focusable()
        .onKeyPress(phases: .down) { press in
            handleKeyPress(press)
        }
        .onChange(of: model.recentreRequest) { _, _ in
            triggerRecentre()
        }
        .onChange(of: model.width) { _, _ in cancelRecentreAnim() }
        .onChange(of: model.distance) { _, _ in cancelRecentreAnim() }
        .onChange(of: model.height) { _, new in if new != state.recentredHeight { cancelRecentreAnim() } }
        .onChange(of: model.tilt) { _, new in if new != state.recentredTilt { cancelRecentreAnim() } }
        .onChange(of: playback.state) { _, s in
            switch s {
            case .bufferFinished:
                if showControls { scheduleHide() }
            case .paused, .error, .playedToTheEnd:
                if !model.isLocked {
                    showControls = true
                    hideTask?.cancel()
                }
            default:
                // Transient .buffering/.preparing (e.g. Skip Intro seek or SponsorBlock skip)
                // must not pop up the cinema control panel.
                break
            }
        }
        .gesture(tapGesture)
        .simultaneousGesture(dragGesture)
        .simultaneousGesture(magnifyGesture)
        .onAppear {
            model.isOpen = true
            model.isLocked = false
            model.lastTick = Date()
            showControls = true
            scheduleHide()
            let screenModel = model
            RemotePlayController.shared.onRecentreCinema = { [weak screenModel] in
                screenModel?.recentreRequest += 1
            }
            MediaControlInput.shared.activate(owner: "cinema", handlers: .init(
                onTogglePlayPause: {
                    playback.togglePlayPause()
                    if !model.isLocked { scheduleHide() }
                },
                onSkip: { delta in
                    playback.coordinator.skip(interval: delta)
                    if !model.isLocked { scheduleHide() }
                },
                onToggleHUD: {
                    if showControls { showControls = false; hideTask?.cancel() } else { scheduleHide() }
                },
                onRecentre: {
                    model.recentreRequest += 1
                }
            ))
            // The picture lives here now: close the player window, keep the film running. The
            // library window goes too — a cinema with the menu floating in it is not a cinema.
            if playback.isActive {
                playback.detachedForImmersive = true
                dismissWindow(id: PlayerWindow.id)
            }
            dismissWindow(id: MainWindow.id)
            DiagLog.log("cinema screen opened (playback active: \(playback.isActive))", "immersive")
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
            recentreTask?.cancel()
            recentreTask = nil
            recentreCountdown = nil
            state.arTask?.cancel()
            state.arTask = nil
            state.arSession?.stop()
            state.arSession = nil
            state.worldTracking = nil
            state.feed?.flush()
            RemotePlayController.shared.onRecentreCinema = nil
            MediaControlInput.shared.deactivate(owner: "cinema")
            model.noteClosed(playback: playback, openWindow: openWindow,
                             reason: "onDisappear; pushed \(state.feed?.pushed ?? 0), dropped \(state.feed?.dropped ?? 0)")
        }
        // PlayStation Remote Play can show its stream here; the controller then belongs to the
        // game, not to the system's UI navigation.
        .handlesGameControllerEvents(matching: .gamepad)
    }

    /// Route the player's frames into the feed.
    private func bindBridge() {
        guard let feed = state.feed else { return }
        ImmersiveScreenBridge.shared.pushFrame = { pixelBuffer, time, doviTexture in
            MainActor.assumeIsolated {
                feed.push(pixelBuffer: pixelBuffer, time: time, doviTexture: doviTexture)
            }
        }
        ImmersiveScreenBridge.shared.pushDoviFrame = { frame, renderer, time in
            MainActor.assumeIsolated {
                feed.push(doviFrame: frame, with: renderer, time: time)
            }
        }
    }

    private func scheduleHide() {
        showControls = true
        hideTask?.cancel()
        let timeout: Duration = model.isLocked ? .seconds(4) : .seconds(5)
        hideTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            if model.isLocked || playback.state == .bufferFinished || RemotePlayController.shared.state == .streaming {
                showControls = false
            }
        }
    }

    private func handleKeyPress(_ press: KeyPress) -> KeyPress.Result {
        guard RemotePlayController.shared.state == .idle else { return .ignored }
        switch press.key {
        case .space:
            playback.togglePlayPause()
            if !model.isLocked { scheduleHide() }
            return .handled
        case .leftArrow:
            playback.coordinator.skip(interval: -10)
            if !model.isLocked { scheduleHide() }
            return .handled
        case .rightArrow:
            playback.coordinator.skip(interval: 30)
            if !model.isLocked { scheduleHide() }
            return .handled
        case .upArrow:
            if let link = BassLinkHolder.shared { link.levelDb = min(12, link.levelDb + 1) }
            if !model.isLocked { scheduleHide() }
            return .handled
        case .downArrow:
            if let link = BassLinkHolder.shared { link.levelDb = max(-12, link.levelDb - 1) }
            if !model.isLocked { scheduleHide() }
            return .handled
        case .escape:
            exitCinemaSpace()
            return .handled
        default:
            let ch = press.characters.lowercased()
            if ch == "r" {
                model.recentreRequest += 1
                return .handled
            }
            if ch == "l" {
                model.isLocked.toggle()
                if model.isLocked { showControls = false; hideTask?.cancel() } else { scheduleHide() }
                return .handled
            }
            return .ignored
        }
    }

    private func exitCinemaSpace() {
        MainWindowTracker.shared.open(openWindow)
        if let item = playback.item {
            openWindow(id: PlayerWindow.id, value: item)
        }
        Task {
            await dismissImmersiveSpace()
            model.noteClosed(playback: playback, openWindow: openWindow, reason: "escape key")
        }
    }

    // MARK: - Recentre (smooth / delayed)

    private func triggerRecentre() {
        recentreTask?.cancel()
        recentreTask = nil
        if model.delayedRecentre {
            recentreTask = Task {
                for remaining in stride(from: 2, through: 1, by: -1) {
                    recentreCountdown = remaining
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { recentreCountdown = nil; return }
                }
                recentreCountdown = nil
                _ = recentre(animated: true)
            }
        } else {
            recentreCountdown = nil
            _ = recentre(animated: true)
        }
    }

    private func cancelRecentreAnim() {
        state.animDuration = 0
    }

    // MARK: - Per-frame

    private func frameTick() {
        let bridge = ImmersiveScreenBridge.shared
        model.lastTick = Date()

        // Smooth recentre interpolation over ~0.25 s.
        if state.animDuration > 0 {
            let elapsed = CACurrentMediaTime() - state.animStart
            let rawT = min(1, max(0, Float(elapsed / state.animDuration)))
            let s = rawT * rawT * (3 - 2 * rawT)
            let vr = bridge.projection.isImmersiveVideo
            let targetPos = vr ? model.headPosition : model.position
            let targetOri = vr
                ? simd_quatf(angle: Float(model.yaw * .pi / 180), axis: [0, 1, 0])
                : model.orientation
            root.position = simd_mix(state.animFromPos, targetPos, SIMD3<Float>(repeating: s))
            root.orientation = simd_slerp(state.animFromOri, targetOri, s)
            if rawT >= 1 {
                state.animDuration = 0
            }
        }

        // MV-HEVC / AVPlayer path: let RealityKit render the video (stereo if the file has it).
        if let player = bridge.avPlayer {
            if state.avPlayerBound !== player {
                var comp = VideoPlayerComponent(avPlayer: player)
                comp.desiredViewingMode = .stereo
                comp.isPassthroughTintingEnabled = false
                videoEntity.components.set(comp)
                state.avPlayerBound = player
                screen.isEnabled = false
                halo.isEnabled = false
                videoEntity.isEnabled = true
                DiagLog.log("AVPlayer video component bound", "immersive")
            }
            // VideoPlayerComponent renders 1 m tall; scale to the configured screen size.
            let h = Float(model.screenHeight)
            videoEntity.scale = [h, h, 1]
            return
        } else if state.avPlayerBound != nil {
            videoEntity.components.remove(VideoPlayerComponent.self)
            state.avPlayerBound = nil
            videoEntity.isEnabled = false
            screen.isEnabled = true
        }

        guard let feed = state.feed else { return }
        if feed.stereo != bridge.stereoFormat { feed.stereo = bridge.stereoFormat }
        if feed.projection != bridge.projection { feed.projection = bridge.projection }
        if feed.swapEyes != model.swapEyes { feed.swapEyes = model.swapEyes }
        let wantGlow = model.ambientGlow > 0.01 && !bridge.projection.isImmersiveVideo
        if feed.ambientGlowEnabled != wantGlow { feed.ambientGlowEnabled = wantGlow }

        if bridge.projection != state.lastProjection {
            state.lastProjection = bridge.projection
            applyMesh(force: true)
            applyTransform()
        }

        updateHalo(enabled: wantGlow, targetColor: feed.ambientColor)

        // Follow the eye aspect once we know the frame size (clamped: a bad value makes the
        // screen a sliver or a tower, which is worse than a wrong aspect).
        let (w, h) = feed.frameSize
        if w > 0, h > 0 {
            let raw = bridge.stereoFormat.displayAspect(frameWidth: Double(w), frameHeight: Double(h))
            let a = min(4.0, max(0.4, raw))
            if abs(a - model.aspect) > 0.01 {
                model.aspect = a
                let msg = "aspect \(String(format: "%.3f", raw)) → \(String(format: "%.3f", a)) from \(w)x\(h) stereo=\(bridge.stereoFormat.rawValue)"
                if msg != state.lastAspectLog { state.lastAspectLog = msg; DiagLog.log(msg, "immersive") }
            }
        }

        let now = Date()
        if now.timeIntervalSince(state.lastStatusLog) > 10 {
            state.lastStatusLog = now
            DiagLog.log("status: pushed \(feed.pushed) dropped \(feed.dropped) frame \(w)x\(h) renderer \(feed.renderer.status.rawValue) ready \(feed.renderer.isReadyForMoreMediaData) src \(bridge.pushFrame == nil ? "unbound" : "bound")", "immersive")
        }
    }

    private func updateHalo(enabled: Bool, targetColor: SIMD3<Float>) {
        if !enabled {
            if halo.isEnabled { halo.isEnabled = false }
            return
        }
        if !halo.isEnabled { halo.isEnabled = true }
        state.currentAmbientColor = simd_mix(state.currentAmbientColor, targetColor, SIMD3<Float>(repeating: 0.08))
        let delta = simd_length(state.currentAmbientColor - state.lastAppliedAmbientColor)
        let glowDelta = abs(model.ambientGlow - state.lastAppliedAmbientGlow)
        guard delta > 0.008 || glowDelta > 0.005 else { return }
        state.lastAppliedAmbientColor = state.currentAmbientColor
        state.lastAppliedAmbientGlow = model.ambientGlow
        let c = state.currentAmbientColor
        var mat = UnlitMaterial(color: UIColor(red: CGFloat(c.x), green: CGFloat(c.y), blue: CGFloat(c.z), alpha: 1.0))
        let opacity = Float(min(1, max(0, model.ambientGlow)) * 0.45)
        mat.blending = .transparent(opacity: .init(floatLiteral: opacity))
        halo.model?.materials = [mat]
    }

    // MARK: - Geometry

    private func applyMesh(force: Bool) {
        let projection = ImmersiveScreenBridge.shared.projection
        let crop = model.uvCrop
        let key = "\(projection.rawValue)-\(model.width)-\(model.screenHeight)-\(model.curvature)-\(model.flipV)-\(model.aspectCrop.rawValue)-\(crop.x.min)-\(crop.y.min)"
        if force || key != state.lastMeshKey {
            state.lastMeshKey = key
            let mesh: MeshResource
            switch projection {
            case .flat:
                mesh = ScreenMesh.make(
                    width: Float(model.width),
                    height: Float(model.screenHeight),
                    curvature: Float(model.curvature),
                    flipV: model.flipV,
                    uvCropY: crop.y,
                    uvCropX: crop.x
                )
            case .vr180:
                mesh = ScreenMesh.makeVR(radius: 20, fullSphere: false, flipV: model.flipV)
            case .vr360:
                mesh = ScreenMesh.makeVR(radius: 20, fullSphere: true, flipV: model.flipV)
            }
            let material: any RealityKit.Material
            if let m = state.material { material = m } else { material = UnlitMaterial(color: .black) }
            if screen.model == nil {
                screen.model = ModelComponent(mesh: mesh, materials: [material])
            } else {
                screen.model?.mesh = mesh
            }
            screen.generateCollisionShapes(recursive: false)
        }

        // Halo mesh behind flat/curved cinema screen.
        let haloKey = "\(projection.rawValue)-\(model.width)-\(model.screenHeight)-\(model.curvature)-\(model.ambientGlow > 0.01)"
        if force || haloKey != state.lastHaloKey {
            state.lastHaloKey = haloKey
            if projection == .flat && model.ambientGlow > 0.01 {
                let haloMesh = ScreenMesh.make(
                    width: Float(model.width * 1.18),
                    height: Float(model.screenHeight * 1.24),
                    curvature: Float(model.curvature),
                    flipV: false
                )
                if halo.model == nil {
                    halo.model = ModelComponent(mesh: haloMesh, materials: [UnlitMaterial(color: .black)])
                } else {
                    halo.model?.mesh = haloMesh
                }
                state.lastAppliedAmbientGlow = -1
            } else {
                halo.isEnabled = false
            }
        }
    }

    private func applyTransform() {
        guard state.animDuration <= 0 else { return }
        if ImmersiveScreenBridge.shared.projection.isImmersiveVideo {
            // VR: sphere centred on the head, yaw only (tilt would tip the horizon).
            root.position = model.headPosition
            root.orientation = simd_quatf(angle: Float(model.yaw * .pi / 180), axis: [0, 1, 0])
        } else {
            root.position = model.position
            root.orientation = model.orientation
        }
    }

    /// Control panel ~1.3 m in front of the viewer, below eye level, facing them (yaw from the
    /// screen so it sits under the picture); subtitles just inside the screen's bottom edge,
    /// scaled with the screen and shifted by SubtitleAppearance's vertical & 3D depth offsets.
    private func placeAttachments() {
        let vr = ImmersiveScreenBridge.shared.projection.isImmersiveVideo
        let halfH = vr ? 0.9 : Float(model.screenHeight) / 2
        // Along the same (tilted) gaze line as the screen, a little below it, facing the viewer.
        let gaze = simd_quatf(angle: Float(model.yaw * .pi / 180), axis: [0, 1, 0])
            * simd_quatf(angle: Float((vr ? 0 : model.tilt) * .pi / 180), axis: [1, 0, 0])
        hud.position = model.headPosition + gaze.act(SIMD3<Float>(0, -0.45, -1.35))
        hud.orientation = gaze * simd_quatf(angle: -0.35, axis: [1, 0, 0])
        if let c = state.controls {
            let hudScale: Float = model.largeControls ? 1.15 : 1.0
            c.scale = SIMD3<Float>(repeating: hudScale)
            c.position = .zero
            c.orientation = simd_quatf(angle: 0, axis: [1, 0, 0])
        }
        if let p = state.prompts {
            p.scale = SIMD3<Float>(repeating: 1)
            p.position = [0.28, 0.08, 0]
            p.orientation = simd_quatf(angle: 0, axis: [1, 0, 0])
        }
        if let subs = state.subtitles {
            let k = vr ? max(0.8, Float(model.distance) / 2.2) : Float(model.width) * 0.8 / (1800 / Self.pointsPerMetre)
            let yOffset = Float(subStyle.verticalOffset) / Self.pointsPerMetre * k
            let zOffset = vr
                ? -Float(model.distance) + 0.2 + Float(subStyle.stereoDepthZ)
                : Float(subStyle.stereoDepthZ)
            subs.scale = SIMD3<Float>(repeating: k)
            subs.position = [0, -halfH + (360 / Self.pointsPerMetre) * k / 2 + 0.05 * k + yOffset, zOffset]
        }
    }

    /// Dome opacity follows "room dim" so passthrough can show through in mixed immersion.
    private func applyDome() {
        guard model.roomDim != state.lastDomeDim else { return }
        state.lastDomeDim = model.roomDim
        var m = UnlitMaterial(color: .black)
        m.blending = .transparent(opacity: .init(floatLiteral: Float(model.roomDim)))
        dome.model?.materials = [m]
    }

    /// Place the screen (or VR sphere) straight ahead of where the user is looking now.
    @discardableResult
    private func recentre(animated: Bool = true) -> Bool {
        guard let world = state.worldTracking,
              let anchor = world.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()), anchor.isTracked else { return false }
        if animated {
            state.animFromPos = root.position
            state.animFromOri = root.orientation
            state.animStart = CACurrentMediaTime()
            state.animDuration = 0.25
        } else {
            state.animDuration = 0
        }
        let t = anchor.originFromAnchorTransform
        let p = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
        let f = -SIMD3<Float>(t.columns.2.x, t.columns.2.y, t.columns.2.z)
        model.recentre(headPosition: p, headForward: f)
        state.recentredTilt = model.tilt
        state.recentredHeight = model.height
        return true
    }

    // MARK: - Gestures

    private var tapGesture: some Gesture {
        SpatialTapGesture()
            .targetedToEntity(where: .has(TapToggleComponent.self))
            .onEnded { _ in
                if showControls { showControls = false; hideTask?.cancel() } else { scheduleHide() }
            }
    }

    /// One line of live state for the panel (the log is the full story).
    private var debugLine: String {
        let f = state.feed
        let (w, h) = f?.frameSize ?? (0, 0)
        let st = f.map { "\($0.renderer.status.rawValue)" } ?? "-"
        return String(format: "frames %d (dropped %d) · %dx%d · aspect %.2f · screen %.1f×%.1f m @ %.1f m · tilt %.0f° · renderer %@%@",
                      f?.pushed ?? 0, f?.dropped ?? 0, w, h, model.effectiveAspect, model.width, model.screenHeight, model.distance, model.tilt, st,
                      f?.lastError.map { " · \($0)" } ?? "")
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .targetedToEntity(screen)
            .onChanged { value in
                guard !model.isLocked else { return }
                cancelRecentreAnim()
                if dragStart == nil { dragStart = root.position }
                guard let start = dragStart else { return }
                guard !ImmersiveScreenBridge.shared.projection.isImmersiveVideo else { return }
                // Dragging moves the screen around the viewer and keeps it facing them.
                let delta = value.convert(value.translation3D, from: .local, to: .scene)
                let p = start + delta - model.headPosition
                let d = max(0.5, simd_length(p))
                model.distance = Double(d)
                model.yaw = Double(atan2(-p.x, -p.z) * 180 / .pi)
                model.tilt = Double(asin(max(-1, min(1, p.y / d))) * 180 / .pi)
                model.height = 0
            }
            .onEnded { _ in dragStart = nil }
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .targetedToEntity(screen)
            .onChanged { value in
                guard !model.isLocked else { return }
                cancelRecentreAnim()
                if scaleStart == nil { scaleStart = model.width }
                guard let s = scaleStart else { return }
                model.width = min(14, max(1, s * Double(value.magnification)))
            }
            .onEnded { _ in scaleStart = nil }
    }
}

/// Progressive-disclosure floating panel under the cinema screen: compact top bar + transport,
/// expandable Screen / Picture / Subtitles drawers, presets, and Remote Play HUD parity.
struct ImmersiveControlPanel: View {
    enum Drawer: Equatable { case screen, picture, subtitles }

    var debugLine: String = ""
    var onInteract: () -> Void = {}
    var onLock: () -> Void = {}
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var model: ImmersiveScreenModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var rp = RemotePlayController.shared
    @ObservedObject private var picture = PictureAdjustments.shared
    @State private var activeDrawer: Drawer? = nil
    @State private var savingPreset = false
    @State private var newPresetName = ""

    var body: some View {
        VStack(spacing: 14) {
            if let item = playback.item, let session = playback.session {
                HStack(spacing: 12) {
                    Text(item.title).font(.title3.weight(.semibold)).lineLimit(1)
                    Spacer()
                    BassStatusChip(session: session)
                    Button { onLock() } label: {
                        Label("Lock", systemImage: "lock")
                    }
                    .help("Lock screen (ignore accidental drags and taps)")
                    StopButton {
                        // End playback here (the audio must stop now, whatever happens to the
                        // scenes next), bring the library back, then take the cinema down.
                        DiagLog.log("stop pressed (cinema)", "player")
                        playback.end()
                        MainWindowTracker.shared.open(openWindow)
                        Task {
                            await dismissImmersiveSpace()
                            model.noteClosed(playback: playback, openWindow: openWindow, reason: "stop")
                        }
                    }
                }
                TransportBar(item: item, playback: playback, session: session,
                             onNextEpisode: { Task { await playback.playNextInCinema() } },
                             onInteract: onInteract)
            } else if rp.cinemaShowing, rp.state == .streaming {
                remotePlayHeader
            } else {
                HStack {
                    Text("Nothing playing").font(.title3).foregroundStyle(.secondary)
                    Spacer()
                    Button { exitCinema() } label: { Label("Exit cinema", systemImage: "rectangle.on.rectangle") }
                        .buttonStyle(.borderedProminent)
                }
            }

            // Compact drawer toggle bar
            HStack(spacing: 12) {
                drawerPill("Screen", systemImage: "display", drawer: .screen)
                drawerPill("Picture", systemImage: "slider.horizontal.3", drawer: .picture)
                if playback.item != nil {
                    drawerPill("Subtitles", systemImage: "captions.bubble", drawer: .subtitles)
                }
                Spacer()
                Button {
                    onInteract()
                    model.recentreRequest += 1
                } label: {
                    Label("Recentre", systemImage: "scope")
                }
                Button { exitCinema() } label: {
                    Label("Exit cinema", systemImage: "rectangle.on.rectangle")
                }
                .buttonStyle(.borderedProminent)
            }
            .font(.callout)

            // Expandable drawer content (one at a time)
            if let activeDrawer {
                Divider()
                switch activeDrawer {
                case .screen:
                    screenDrawer
                case .picture:
                    VStack(alignment: .leading, spacing: 10) { PictureAdjustmentControls() }
                        .frame(maxWidth: 680, alignment: .leading)
                case .subtitles:
                    SubtitleStyleControls(showStereoDepth: true, onInteract: onInteract)
                        .frame(maxWidth: 640, alignment: .leading)
                }
            }

            if !debugLine.isEmpty {
                Text(debugLine).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(22)
        .frame(width: 1180)
        .glassBackgroundEffect()
        .onChange(of: model.width) { _, _ in onInteract() }
        .onChange(of: model.distance) { _, _ in onInteract() }
        .onChange(of: model.curvature) { _, _ in onInteract() }
        .onChange(of: model.height) { _, _ in onInteract() }
        .onChange(of: model.tilt) { _, _ in onInteract() }
        .onChange(of: picture.values) { _, _ in onInteract() }
        .onChange(of: model.roomDim) { _, _ in onInteract() }
        .onChange(of: model.darkRoom) { _, _ in onInteract() }
        .onChange(of: model.flipV) { _, _ in onInteract() }
        .onChange(of: model.aspectCrop) { _, _ in onInteract() }
        .onChange(of: model.swapEyes) { _, _ in onInteract() }
        .onChange(of: model.ambientGlow) { _, _ in onInteract() }
    }

    @ViewBuilder
    private func drawerPill(_ title: String, systemImage: String, drawer: Drawer) -> some View {
        let open = activeDrawer == drawer
        Button {
            onInteract()
            withAnimation(.easeInOut(duration: 0.18)) {
                activeDrawer = open ? nil : drawer
            }
        } label: {
            Label(title, systemImage: systemImage)
        }
        .buttonStyle(.bordered)
        .tint(open ? Color.accentColor : nil)
    }

    // MARK: - Remote Play Cinema HUD Parity (4.2)

    private var remotePlayHeader: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Text(rp.activeConsole?.displayName ?? "PlayStation")
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)

                if let pct = rp.controllerBatteryPercent {
                    Label("\(pct)%", systemImage: batterySymbol(for: pct))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                        .foregroundStyle(rp.controllerLowBattery ? .orange : .primary)
                }

                Spacer()

                BassLevelMenu()

                Button {
                    onInteract()
                    rp.showStats.toggle()
                } label: {
                    Label("Stats", systemImage: rp.showStats ? "chart.bar.fill" : "chart.bar")
                }

                #if canImport(MetalFX)
                if #available(visionOS 1.0, tvOS 27.2, *) {
                    Button {
                        onInteract()
                        rp.settings.upscale4K.toggle()
                    } label: {
                        Label("4K", systemImage: rp.settings.upscale4K ? "sparkles.tv.fill" : "sparkles.tv")
                    }
                    .tint(rp.settings.upscale4K ? Color.accentColor : nil)
                    .help("MetalFX 4K upscaling (applies on next stream)")
                }
                #endif

                // visionOS keeps the controller's own PS button for its system menu.
                Menu {
                    Button { onInteract(); rp.pressPS(long: false) } label: {
                        Label("Tap PS button", systemImage: "house.fill")
                    }
                    Button { onInteract(); rp.pressPS(long: true) } label: {
                        Label("Hold PS button (Home)", systemImage: "house.circle.fill")
                    }
                } label: {
                    Label("PS", systemImage: "house.fill")
                } primaryAction: {
                    onInteract()
                    rp.pressPS(long: false)
                }

                Button { onInteract(); rp.sleepConsole() } label: {
                    Label("Rest mode", systemImage: "moon.fill")
                }

                Button { onLock() } label: {
                    Image(systemName: "lock")
                }
                .help("Lock screen")
            }

            if rp.showStats {
                CinemaRemotePlayStatsStrip(stats: rp.stats)
            }
        }
    }

    private func batterySymbol(for percent: Int) -> String {
        switch percent {
        case 85...100: return "battery.100percent"
        case 60..<85: return "battery.75percent"
        case 35..<60: return "battery.50percent"
        case 15..<35: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    // MARK: - Screen Drawer (Presets, Geometry, Crop, 3D, Ambient Glow, Comfort)

    private var screenDrawer: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Presets row
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(model.allPresets) { preset in
                        HStack(spacing: 4) {
                            Button(preset.name) {
                                onInteract()
                                model.apply(preset)
                            }
                            .buttonStyle(.bordered)
                            if !model.isBuiltIn(preset) {
                                Button(role: .destructive) {
                                    onInteract()
                                    model.deletePreset(id: preset.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill").font(.caption)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    if savingPreset {
                        HStack(spacing: 6) {
                            TextField("Preset name", text: $newPresetName)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 170)
                            Button("Save") {
                                onInteract()
                                model.saveCurrentPreset(name: newPresetName)
                                newPresetName = ""
                                savingPreset = false
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("Cancel") {
                                newPresetName = ""
                                savingPreset = false
                            }
                        }
                    } else {
                        Button {
                            onInteract()
                            savingPreset = true
                        } label: {
                            Label("Save preset", systemImage: "plus")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }

            // Geometry & Environment grid
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Label("Size", systemImage: "arrow.up.left.and.arrow.down.right")
                    Slider(value: $model.width, in: 1...14).frame(width: 190)
                    Label("Distance", systemImage: "arrow.left.and.right")
                    Slider(value: $model.distance, in: 1...10).frame(width: 190)
                    Label("Curve", systemImage: "rectangle.portrait.and.arrow.right")
                    Slider(value: $model.curvature, in: 0...1).frame(width: 160)
                    Button("Reset") { onInteract(); model.reset() }
                }
                GridRow {
                    Label("Height", systemImage: "arrow.up.and.down")
                    Slider(value: $model.height, in: -2...2).frame(width: 190)
                    Label("Tilt", systemImage: "rotate.3d")
                    Slider(value: $model.tilt, in: -60...85).frame(width: 190)
                    Label("Ambient glow", systemImage: "rays")
                    Slider(value: $model.ambientGlow, in: 0...1).frame(width: 160)
                    Text(String(format: "%.0f°", model.tilt)).font(.caption).foregroundStyle(.secondary)
                }
                GridRow {
                    Label("Room dim", systemImage: "lightbulb")
                    Slider(value: $model.roomDim, in: 0...1).frame(width: 190)
                        .disabled(model.darkRoom)
                    Picker("Aspect crop", selection: $model.aspectCrop) {
                        ForEach(AspectCrop.allCases) { crop in
                            Text(crop.label).tag(crop)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                    .gridCellColumns(3)
                    Toggle("Swap 3D eyes", isOn: $model.swapEyes)
                        .gridCellColumns(2)
                }
            }
            .font(.callout)

            HStack(spacing: 20) {
                Toggle("Full immersion", isOn: $model.darkRoom)
                Toggle("2 s recentre delay", isOn: $model.delayedRecentre)
                Toggle("Large controls", isOn: $model.largeControls)
                Toggle("Flip", isOn: $model.flipV)
                Toggle("Diagnostics", isOn: $model.showDiagnosticsInCinema)
            }
            .font(.callout)
            .toggleStyle(.button)
        }
    }

    /// Back to the window: open it (or the library when nothing plays) *before* the space goes,
    /// so the user is never left in an empty void if the space's onDisappear does not run.
    private func exitCinema() {
        DiagLog.log("exit cinema pressed", "immersive")
        MainWindowTracker.shared.open(openWindow)
        if let item = playback.item {
            openWindow(id: PlayerWindow.id, value: item)
        }
        Task {
            await dismissImmersiveSpace()
            model.noteClosed(playback: playback, openWindow: openWindow, reason: "exit button")
        }
    }
}

private struct CinemaRemotePlayStatsStrip: View {
    @ObservedObject var stats: RemotePlayStats

    var body: some View {
        HStack(spacing: 14) {
            Text("\(stats.size) · \(stats.fps) fps")
            Text("Lost \(stats.lost) · Errors \(stats.failed)")
            Text("Audio \(stats.audioMs) ms · Underruns \(stats.underruns)")
            Spacer()
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

/// Open / close button for the cinema screen (used by the player chrome).
struct ImmersiveScreenToggle: View {
    @EnvironmentObject private var model: ImmersiveScreenModel
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.openImmersiveSpace) private var openSpace
    @Environment(\.dismissImmersiveSpace) private var dismissSpace
    @Environment(\.openWindow) private var openWindow
    var compact = false

    var body: some View {
        Button {
            Task {
                if model.isOpen {
                    MainWindowTracker.shared.open(openWindow)
                    if let item = playback.item { openWindow(id: PlayerWindow.id, value: item) }
                    await dismissSpace()
                    model.noteClosed(playback: playback, openWindow: openWindow, reason: "toggle")
                } else {
                    let result = await openSpace(id: ImmersiveScreenSpace.id)
                    DiagLog.log("openImmersiveSpace → \(result)", "immersive")
                }
            }
        } label: {
            if compact {
                Image(systemName: model.isOpen ? "rectangle.inset.filled.on.rectangle" : "rectangle.on.rectangle")
            } else {
                Label(model.isOpen ? "Exit cinema" : "Cinema", systemImage: "rectangle.inset.filled.on.rectangle")
            }
        }
        .help(model.isOpen ? "Exit cinema" : "Cinema screen")
    }
}

/// Picture and subtitle controls (sheet from the player window).
struct ImmersiveScreenSettings: View {
    @EnvironmentObject private var model: ImmersiveScreenModel

    var body: some View {
        Form {
            Section("Subtitles") {
                SubtitleStyleControls(showStereoDepth: true)
            }
            Section("Picture adjustment") {
                PictureAdjustmentControls()
            }
            // Screen placement, room dimming and flip live on the cinema panel, where they act at
            // once; in the window they did nothing.
        }
        .formStyle(.grouped)
    }
}

enum ImmersiveScreenSpace {
    static let id = "cinema-screen"
}

extension ImmersiveScreenModel {
    /// Bookkeeping once the space is gone, from whichever path noticed it first (button, the
    /// view's onDisappear, or a window seeing a stale tick). Idempotent. Brings the windows back.
    func noteClosed(playback: PlaybackController, openWindow: OpenWindowAction, reason: String) {
        guard isOpen else { return }
        isOpen = false
        isLocked = false
        ImmersiveScreenBridge.shared.pushFrame = nil
        ImmersiveScreenBridge.shared.pushDoviFrame = nil
        let wasDetached = playback.detachedForImmersive
        playback.detachedForImmersive = false
        MainWindowTracker.shared.open(openWindow)
        if wasDetached, let item = playback.item {
            openWindow(id: PlayerWindow.id, value: item)
        }
        DiagLog.log("cinema closed (\(reason)); player window back: \(wasDetached && playback.item != nil)", "immersive")
        RemotePlayController.shared.noteCinemaClosed(openWindow: openWindow)
    }

    /// Called when a window appears or becomes active: if the model still thinks the cinema is
    /// open but it has not rendered for a while, the system took it down without telling us.
    func reconcile(playback: PlaybackController, openWindow: OpenWindowAction) {
        if isStale { noteClosed(playback: playback, openWindow: openWindow, reason: "stale tick") }
    }
}
#endif
