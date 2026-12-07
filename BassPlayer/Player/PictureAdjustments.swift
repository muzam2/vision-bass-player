import Combine
import CoreImage
import CoreVideo
import Foundation
import KSPlayer

/// The user's picture controls (Settings → Picture adjustment). One set for everything the app
/// shows: films in the window and the cinema, and Remote Play. At the neutral values nothing is
/// processed, so the controls cost nothing until they are moved.
final class PictureAdjustments: ObservableObject, @unchecked Sendable {
    static let shared = PictureAdjustments()

    struct Values: Codable, Equatable {
        /// Added to every channel (Core Image colour controls). 0 = neutral.
        var brightness = 0.0
        /// 1 = neutral.
        var contrast = 1.0
        /// 0 = black and white, 1 = neutral.
        var saturation = 1.0
        /// Power applied to the picture: above 1 darkens the mid-tones, below 1 lifts them.
        var gamma = 1.0
        /// Luminance sharpening (Core Image sharpen luminance). 0 = off.
        var sharpness = 0.0

        var isNeutral: Bool { self == Values() }

        static let brightnessRange = -0.25...0.25
        static let contrastRange = 0.5...1.5
        static let saturationRange = 0.0...2.0
        static let gammaRange = 0.6...1.6
        static let sharpnessRange = 0.0...1.5
    }

    @Published var values: Values {
        didSet {
            lock.lock(); snapshot = values; lock.unlock()
            saveWorkItem?.cancel()
            let toSave = values
            let work = DispatchWorkItem {
                if let data = try? JSONEncoder().encode(toSave) {
                    UserDefaults.standard.set(data, forKey: Self.key)
                }
            }
            saveWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
        }
    }

    /// Thread-safe copy for the render threads.
    var current: Values { lock.lock(); defer { lock.unlock() }; return snapshot }

    /// 4K upscaling (MetalFX) for films, YouTube and everything else the film player shows.
    /// Off by default: it costs GPU time and memory on every frame.
    @Published var upscaleFilms: Bool {
        didSet {
            lock.lock(); upscaleSnapshot = upscaleFilms; lock.unlock()
            UserDefaults.standard.set(upscaleFilms, forKey: "picture.upscaleFilms")
            if !upscaleFilms {
                releaseFilmUpscaler?()
            }
        }
    }
    var upscaleFilmsNow: Bool { lock.lock(); defer { lock.unlock() }; return upscaleSnapshot }
    private var upscaleSnapshot = false

    func reset() { values = Values() }

    private static let key = "picture.adjust"
    private let lock = NSLock()
    private var snapshot: Values
    private var saveWorkItem: DispatchWorkItem?
    private var releaseFilmUpscaler: (() -> Void)?

    private init() {
        var v = Values()
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(Values.self, from: data) {
            v = saved
        }
        values = v
        snapshot = v
        let up = UserDefaults.standard.bool(forKey: "picture.upscaleFilms")
        upscaleFilms = up
        upscaleSnapshot = up
    }

    /// Film playback: every hardware frame KSPlayer shows (window, cinema, timestamped pump)
    /// goes through the processor. Remote Play applies the same values in its own frame path.
    func installFilmHook() {
        let processor = PictureProcessor(label: "film")
        // 4K upscaling when switched on (it applies the picture controls in the same pass);
        // otherwise the picture controls alone, at the frame's own size.
        var upscale: (CVPixelBuffer) -> CVPixelBuffer? = { _ in nil }
        #if canImport(MetalFX)
        if #available(visionOS 1.0, tvOS 27.1, iOS 16.0, macOS 13.0, *) {
            // Allocate lazily on the first upscaled frame so turning upscaling off costs zero GPU
            // memory/CIContext overhead, and release pools when switched off.
            let upscalerLock = NSLock()
            var filmUpscaler: RemotePlayUpscaler?
            var initFailed = false
            releaseFilmUpscaler = {
                upscalerLock.lock()
                let u = filmUpscaler
                upscalerLock.unlock()
                u?.releaseResources()
            }
            upscale = { [weak self] pb in
                guard let self, self.upscaleFilmsNow else { return nil }
                upscalerLock.lock()
                var u = filmUpscaler
                if u == nil && !initFailed {
                    u = RemotePlayUpscaler(label: "film")
                    filmUpscaler = u
                    if u == nil { initFailed = true }
                }
                upscalerLock.unlock()
                return u?.upscale(pb)
            }
        }
        #endif
        VideoFrameTransform.shared.transform = { [weak self] pixelBuffer in
            guard let self else { return nil }
            return upscale(pixelBuffer) ?? processor.process(pixelBuffer, self.current)
        }
    }
}

/// The Core Image chain behind the picture controls.
enum PictureFilter {
    static func apply(_ v: PictureAdjustments.Values, to image: CIImage) -> CIImage {
        let extent = image.extent
        var out = image
        if v.brightness != 0 || v.contrast != 1 || v.saturation != 1 {
            out = out.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: v.brightness,
                kCIInputContrastKey: v.contrast,
                kCIInputSaturationKey: v.saturation,
            ])
        }
        if v.gamma != 1 {
            out = out.applyingFilter("CIGammaAdjust", parameters: ["inputPower": v.gamma])
        }
        if v.sharpness > 0 {
            // Clamp first so the edges don't darken where the kernel reads outside the frame.
            out = out.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [
                kCIInputSharpnessKey: v.sharpness,
                kCIInputRadiusKey: 1.5,
            ])
        }
        return out.cropped(to: extent)
    }
}

/// Renders an adjusted copy of a frame in the same size and (uncompressed) pixel format, with
/// the source's colour tags, so whatever shows it — display layer, video renderer, cinema
/// material — needs no change. SDR and HDR (10-bit) alike: Core Image reads the source's
/// transfer function and writes the same one back.
final class PictureProcessor: @unchecked Sendable {
    /// Set on a frame that already carries the adjustment, so a later stage (the cinema feed)
    /// doesn't apply it twice.
    static let appliedKey = "BassPlayerPictureApplied" as CFString

    static func isApplied(_ pb: CVPixelBuffer) -> Bool {
        CVBufferCopyAttachment(pb, appliedKey, nil) != nil
    }

    static func markApplied(_ pb: CVPixelBuffer) {
        CVBufferSetAttachment(pb, appliedKey, kCFBooleanTrue, .shouldNotPropagate)
    }

    private let label: String
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolKey = ""
    private var loggedOn = false
    private var loggedFormats = Set<OSType>()

    init(label: String) { self.label = label }

    /// The adjusted frame, or nil to show the original (neutral values, already adjusted, or a
    /// pixel format Core Image can't write).
    func process(_ src: CVPixelBuffer, _ v: PictureAdjustments.Values) -> CVPixelBuffer? {
        guard !v.isNeutral, !Self.isApplied(src) else { return nil }
        return autoreleasepool {
            let inFormat = CVPixelBufferGetPixelFormatType(src)
            lock.lock(); defer { lock.unlock() }
            guard let outFormat = Self.outputFormat(for: inFormat) else {
                if loggedFormats.insert(inFormat).inserted {
                    DiagLog.log("picture adjustment (\(label)): pixel format '\(pixelFormatName(inFormat))' not supported; shown unadjusted", "picture")
                }
                return nil
            }
            let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
            guard let dst = dequeue(width: w, height: h, format: outFormat) else { return nil }
            CVBufferRemoveAllAttachments(dst)
            CVBufferPropagateAttachments(src, dst)
            var colorSpace: CGColorSpace?
            if let attachments = CVBufferCopyAttachments(src, .shouldPropagate) {
                colorSpace = CVImageBufferCreateColorSpaceFromAttachments(attachments)?.takeRetainedValue()
            }
            let image = PictureFilter.apply(v, to: CIImage(cvPixelBuffer: src))
            context.render(image, to: dst, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
            Self.markApplied(dst)
            if !loggedOn {
                loggedOn = true
                DiagLog.log("picture adjustment (\(label)) on: \(w)x\(h) '\(pixelFormatName(inFormat))'", "picture")
            }
            return dst
        }
    }

    /// Core Image writes plain 8- and 10-bit 4:2:0 and BGRA. VideoToolbox's lossless/lossy
    /// compressed layouts ('&8v0', '&xv0', '-8v0'…) can be read but not written, so those come
    /// back as the plain layout with the same bit depth and range.
    static func outputFormat(for f: OSType) -> OSType? {
        switch f {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_32BGRA:
            return f
        default:
            let c = Array(pixelFormatName(f))
            guard c.count == 4, c[0] == "&" || c[0] == "-", c[3] == "0" else { return nil }
            let tenBit = c[1] == "x"
            let full = c[2] == "f"
            switch (tenBit, full) {
            case (false, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            case (false, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            case (true, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            case (true, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            }
        }
    }

    private func dequeue(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        let key = "\(width)x\(height)-\(format)"
        if pool == nil || key != poolKey {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                    [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary,
                                    attrs as CFDictionary, &p)
            pool = p
            poolKey = key
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess else { return nil }
        return pb
    }
}

/// 'abcd' for an OSType pixel format.
func pixelFormatName(_ f: OSType) -> String {
    let bytes = [UInt8((f >> 24) & 0xff), UInt8((f >> 16) & 0xff), UInt8((f >> 8) & 0xff), UInt8(f & 0xff)]
    return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08x", f)
}
