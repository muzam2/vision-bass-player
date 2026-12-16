#if os(visionOS)
import Foundation
import SwiftUI
import RealityKit

/// Aspect-ratio crop override for the cinema screen.
enum AspectCrop: String, CaseIterable, Identifiable, Codable {
    case auto
    case fill239
    case fill169

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .fill239: return "Fill 2.39:1"
        case .fill169: return "Fill 16:9"
        }
    }

    var targetAspect: Double? {
        switch self {
        case .auto: return nil
        case .fill239: return 2.39
        case .fill169: return 16.0 / 9.0
        }
    }
}

/// Saved cinema geometry + room preset.
struct ScreenPreset: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var width: Double
    var distance: Double
    var height: Double
    var tilt: Double
    var curvature: Double
    var roomDim: Double
    var darkRoom: Bool

    static let builtIn: [ScreenPreset] = [
        ScreenPreset(id: "builtin.imax", name: "IMAX Curved", width: 8.5, distance: 3.5, height: 0, tilt: 0, curvature: 0.45, roomDim: 1.0, darkRoom: true),
        ScreenPreset(id: "builtin.cinema", name: "Flat Cinema", width: 6.5, distance: 3.5, height: 0, tilt: 0, curvature: 0.0, roomDim: 1.0, darkRoom: true),
        ScreenPreset(id: "builtin.lying", name: "Lying Down", width: 5.5, distance: 3.2, height: 0, tilt: 55, curvature: 0.25, roomDim: 1.0, darkRoom: true),
        ScreenPreset(id: "builtin.gaming", name: "Gaming 16:9", width: 4.8, distance: 3.0, height: 0, tilt: 0, curvature: 0.15, roomDim: 0.85, darkRoom: false),
    ]
}

/// Shared state for the immersive cinema screen: geometry, placement and environment.
/// Persisted so the screen comes back where you left it.
@MainActor
final class ImmersiveScreenModel: ObservableObject {
    private let d = UserDefaults.standard

    @Published var isOpen = false
    /// Prevents accidental drag/pinch/HUD popups; always resets when leaving the cinema.
    @Published var isLocked = false
    /// Last RealityKit frame tick while open. The system can take the space down (Digital Crown,
    /// device removed) without delivering onDisappear; a stale tick with `isOpen` reveals that.
    var lastTick = Date.distantPast
    var isStale: Bool { isOpen && Date().timeIntervalSince(lastTick) > 2 }
    @Published var aspect: Double = 16.0 / 9.0
    /// Bumped by the UI to ask the view to recentre on the current head pose.
    @Published var recentreRequest = 0
    /// Bumped when the player goes away while the screen is open (RootView dismisses the space).
    @Published var closeRequest = 0

    /// Screen width in metres. Height follows the effective aspect ratio.
    @Published var width: Double { didSet { d.set(width, forKey: "imm.width") } }
    /// Distance in front of you (metres) and height relative to eye level.
    @Published var distance: Double { didSet { d.set(distance, forKey: "imm.distance") } }
    @Published var height: Double { didSet { d.set(height, forKey: "imm.height") } }
    /// Tilt in degrees: positive leans the top of the screen away (good for lying down).
    @Published var tilt: Double { didSet { d.set(tilt, forKey: "imm.tilt") } }
    @Published var yaw: Double { didSet { d.set(yaw, forKey: "imm.yaw") } }
    /// 0 = flat, 1 = tightly curved.
    @Published var curvature: Double { didSet { d.set(curvature, forKey: "imm.curve") } }
    /// Full immersion (default). The black dome is always present; this additionally hides passthrough.
    @Published var darkRoom: Bool { didSet { d.set(darkRoom, forKey: "imm.dark") } }
    /// Flip texture vertically if the picture renders upside down.
    @Published var flipV: Bool { didSet { d.set(flipV, forKey: "imm.flipV") } }
    @Published var hdr: Bool { didSet { d.set(hdr, forKey: "imm.hdr") } }
    /// Older per-cinema picture values, no longer shown or applied: picture adjustment is now
    /// app-wide (`PictureAdjustments`). Kept so saved settings still decode.
    @Published var brightness: Double { didSet { d.set(brightness, forKey: "imm.brightness") } }
    @Published var contrast: Double { didSet { d.set(contrast, forKey: "imm.contrast") } }
    @Published var saturation: Double { didSet { d.set(saturation, forKey: "imm.saturation") } }
    /// Extra exposure for HDR content in stops (4XVR's "HDR luminance").
    @Published var hdrBoost: Double { didSet { d.set(hdrBoost, forKey: "imm.hdrBoost") } }
    /// 0 = see the room, 1 = black (dome opacity). Only visible when full immersion is off.
    @Published var roomDim: Double { didSet { d.set(roomDim, forKey: "imm.roomDim") } }
    /// Optional aspect crop (e.g. trim 16:9 letterbox bars to true 2.39:1 CinemaScope).
    @Published var aspectCrop: AspectCrop { didSet { d.set(aspectCrop.rawValue, forKey: "imm.aspectCrop") } }
    /// Swap left/right eyes on packed 3D (SBS / TAB) streams.
    @Published var swapEyes: Bool { didSet { d.set(swapEyes, forKey: "imm.swapEyes") } }
    /// Ambient edge glow intensity behind the cinema screen (0 = off, 1 = strong).
    @Published var ambientGlow: Double { didSet { d.set(ambientGlow, forKey: "imm.ambientGlow") } }
    /// Wait 2 seconds before capturing head pose on recentre (handy when settling back).
    @Published var delayedRecentre: Bool { didSet { d.set(delayedRecentre, forKey: "imm.delayedRecentre") } }
    /// Slightly larger HUD controls for comfortable dark-room gaze targeting.
    @Published var largeControls: Bool { didSet { d.set(largeControls, forKey: "imm.largeControls") } }
    /// Show the one-line frame/renderer diagnostics footer inside the cinema panel.
    @Published var showDiagnosticsInCinema: Bool { didSet { d.set(showDiagnosticsInCinema, forKey: "imm.showDiag") } }
    /// User-saved screen presets.
    @Published private(set) var customPresets: [ScreenPreset] = [] { didSet { persistCustomPresets() } }
    /// Where the user's head is (set by recentre); VR spheres are centred here.
    @Published var headPosition: SIMD3<Float> = [0, 1.4, 0]

    /// Cinema defaults: a screen spanning ~85° of view, like the "giant screen" modes of the
    /// commercial players, in a black void.
    static let defaultWidth = 6.5
    static let defaultDistance = 3.5
    static let defaultCurve = 0.0   // flat; curve is a slider on the cinema panel

    init() {
        let d = UserDefaults.standard
        // Layout v2 (2026-11-08): the first version's 4 m screen was a TV, not a cinema; values
        // saved by the broken settings popover are discarded once.
        if d.integer(forKey: "imm.layoutVersion") < 3 {
            for k in ["imm.width", "imm.distance", "imm.height", "imm.tilt", "imm.yaw", "imm.curve"] { d.removeObject(forKey: k) }
            d.set(3, forKey: "imm.layoutVersion")
        }
        // Layout v4: height became an offset from the gaze line and tilt the gaze pitch.
        if d.integer(forKey: "imm.layoutVersion") < 4 {
            for k in ["imm.height", "imm.tilt"] { d.removeObject(forKey: k) }
            d.set(4, forKey: "imm.layoutVersion")
        }
        func num(_ k: String, _ def: Double) -> Double { d.object(forKey: k) == nil ? def : d.double(forKey: k) }
        width = num("imm.width", Self.defaultWidth)
        distance = num("imm.distance", Self.defaultDistance)
        height = num("imm.height", 0)          // metres above/below the gaze line
        tilt = num("imm.tilt", 0)
        yaw = num("imm.yaw", 0)
        curvature = num("imm.curve", Self.defaultCurve)
        darkRoom = d.object(forKey: "imm.dark") == nil ? true : d.bool(forKey: "imm.dark")
        flipV = d.bool(forKey: "imm.flipV")
        hdr = d.object(forKey: "imm.hdr") == nil ? true : d.bool(forKey: "imm.hdr")
        brightness = num("imm.brightness", 0)
        contrast = num("imm.contrast", 1)
        saturation = num("imm.saturation", 1)
        hdrBoost = num("imm.hdrBoost", 0)
        roomDim = num("imm.roomDim", 1)
        aspectCrop = AspectCrop(rawValue: d.string(forKey: "imm.aspectCrop") ?? "") ?? .auto
        swapEyes = d.bool(forKey: "imm.swapEyes")
        ambientGlow = min(1, max(0, num("imm.ambientGlow", 0.0)))
        delayedRecentre = d.bool(forKey: "imm.delayedRecentre")
        largeControls = d.bool(forKey: "imm.largeControls")
        showDiagnosticsInCinema = d.bool(forKey: "imm.showDiag")
        if let data = d.data(forKey: "imm.customPresets"),
           let decoded = try? JSONDecoder().decode([ScreenPreset].self, from: data) {
            customPresets = decoded
        }
    }

    var allPresets: [ScreenPreset] { ScreenPreset.builtIn + customPresets }

    func isBuiltIn(_ preset: ScreenPreset) -> Bool {
        ScreenPreset.builtIn.contains { $0.id == preset.id }
    }

    func apply(_ preset: ScreenPreset) {
        width = preset.width
        distance = preset.distance
        height = preset.height
        tilt = preset.tilt
        curvature = preset.curvature
        roomDim = preset.roomDim
        darkRoom = preset.darkRoom
        DiagLog.log("applied screen preset '\(preset.name)'", "immersive")
    }

    func saveCurrentPreset(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = ScreenPreset(
            id: "custom.\(UUID().uuidString)",
            name: trimmed,
            width: width,
            distance: distance,
            height: height,
            tilt: tilt,
            curvature: curvature,
            roomDim: roomDim,
            darkRoom: darkRoom
        )
        customPresets.append(preset)
        DiagLog.log("saved custom screen preset '\(trimmed)'", "immersive")
    }

    func deletePreset(id: String) {
        customPresets.removeAll { $0.id == id }
    }

    private func persistCustomPresets() {
        if let data = try? JSONEncoder().encode(customPresets) {
            d.set(data, forKey: "imm.customPresets")
        }
    }

    var pictureIsNeutral: Bool { brightness == 0 && contrast == 1 && saturation == 1 && hdrBoost == 0 }

    func resetPicture() { brightness = 0; contrast = 1; saturation = 1; hdrBoost = 0 }

    /// Effective screen aspect ratio, honouring any manual aspect crop override.
    var effectiveAspect: Double {
        aspectCrop.targetAspect ?? aspect
    }

    var screenHeight: Double { width / max(0.4, effectiveAspect) }

    /// UV crop ranges for the screen mesh when `aspectCrop` trims top/bottom or left/right bars.
    var uvCrop: (x: (min: Float, max: Float), y: (min: Float, max: Float)) {
        guard let target = aspectCrop.targetAspect, aspect > 0.1 else {
            return ((0, 1), (0, 1))
        }
        if target > aspect + 0.01 {
            // Target is wider (e.g. 2.39:1 on 16:9 letterboxed): crop top and bottom bars.
            let visibleV = Float(max(0.2, min(1.0, aspect / target)))
            let margin = (1 - visibleV) * 0.5
            return ((0, 1), (margin, 1 - margin))
        } else if target < aspect - 0.01 {
            // Target is narrower (e.g. 16:9 on 2.39:1 scope): crop left and right edges.
            let visibleU = Float(max(0.2, min(1.0, target / aspect)))
            let margin = (1 - visibleU) * 0.5
            return ((margin, 1 - margin), (0, 1))
        }
        return ((0, 1), (0, 1))
    }

    /// Defaults for size and shape, then the screen is put back on the current gaze line.
    func reset() {
        width = Self.defaultWidth; distance = Self.defaultDistance
        height = 0; curvature = Self.defaultCurve
        aspectCrop = .auto
        recentreRequest += 1
    }

    /// Put the screen on the line the user is looking along right now, at the current distance:
    /// yaw from the horizontal heading, tilt from the pitch (so lying down and looking at the
    /// ceiling puts the screen above you, facing down). Height offset is cleared.
    func recentre(headPosition p: SIMD3<Float>, headForward f: SIMD3<Float>) {
        headPosition = p
        let fh = SIMD3<Float>(f.x, 0, f.z)
        if simd_length(fh) > 0.01 {
            yaw = Double(atan2(-fh.x, -fh.z) * 180 / .pi)
        }
        tilt = Double(asin(max(-1, min(1, f.y))) * 180 / .pi)
        height = 0
        DiagLog.log(String(format: "recentre: head (%.2f, %.2f, %.2f) yaw %.0f° pitch %.0f°", p.x, p.y, p.z, yaw, tilt), "immersive")
    }

    /// Yaw (around Y) then tilt (around X). Positive tilt raises the screen above the eye line
    /// and turns it to face down at the viewer; negative lowers it.
    var orientation: simd_quatf {
        let y = simd_quatf(angle: Float(yaw * .pi / 180), axis: [0, 1, 0])
        let t = simd_quatf(angle: Float(tilt * .pi / 180), axis: [1, 0, 0])
        return y * t
    }

    /// Screen centre: `distance` along the tilted gaze line from the head, plus the height offset.
    var position: SIMD3<Float> {
        let t = Float(tilt * .pi / 180)
        let yawQ = simd_quatf(angle: Float(yaw * .pi / 180), axis: [0, 1, 0])
        let ahead = yawQ.act(SIMD3<Float>(0, 0, -Float(distance) * cos(t)))
        return SIMD3<Float>(headPosition.x, headPosition.y, headPosition.z) + ahead + SIMD3<Float>(0, Float(distance) * sin(t) + Float(height), 0)
    }
}
#endif
