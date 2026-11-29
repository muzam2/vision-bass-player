// MetalFX isn't in the simulator SDKs: the upscaler exists on devices only (the UI-screenshot
// workflow builds for the simulator).
#if canImport(MetalFX)
import CoreImage
import CoreVideo
import Metal
import MetalFX
import os

/// Upscales a decoded frame to 4K with MetalFX spatial upscaling, so the picture is sharper than
/// the display's default bilinear stretch — on the window and, more usefully, on the big cinema
/// screen. Used by Remote Play (PS5 maxes out at 1080p) and, when switched on, by the film
/// player (on the decode thread, via KSPlayer's VideoFrameTransform). SDR and HDR both:
///
/// - SDR (8-bit 4:2:0): Core Image renders BT.709 RGB, MetalFX upscales, out comes BGRA tagged
///   BT.709 (untagged RGB looked washed out in the cinema).
/// - HDR (10-bit 4:2:0, PQ or HLG): Core Image renders PQ-encoded BT.2020 into a half-float
///   texture, MetalFX upscales into 10-bit RGB (ARGB2101010, tagged BT.2020 / PQ) — the format
///   the cinema already shows Dolby Vision in.
///
/// The picture controls (Settings → Picture adjustment) are applied in the same Core Image pass,
/// so they cost nothing extra here. Any failure returns `nil` and the caller shows the native
/// frame (with the picture controls applied separately), so the stream never breaks.
@available(visionOS 1.0, tvOS 27.1, iOS 16.0, macOS 13.0, *)
final class RemotePlayUpscaler {
    private struct Mode: Equatable {
        let hdr: Bool
        var textureIn: MTLPixelFormat { hdr ? .rgba16Float : .bgra8Unorm }
        var textureOut: MTLPixelFormat { hdr ? .bgr10a2Unorm : .bgra8Unorm }
        var bufferFormat: OSType { hdr ? kCVPixelFormatType_ARGB2101010LEPacked : kCVPixelFormatType_32BGRA }
        var colorSpace: CGColorSpace {
            CGColorSpace(name: hdr ? CGColorSpace.itur_2100_PQ : CGColorSpace.itur_709)!
        }
        var label: String { hdr ? "HDR" : "SDR" }
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext

    private var mode: Mode?
    private var scaler: MTLFXSpatialScaler?
    private var inputTexture: MTLTexture?
    private var pool: CVPixelBufferPool?
    private var outputTextureUsage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    private var inW = 0, inH = 0, outW = 0, outH = 0
    private let label: String
    /// A mode MetalFX turned down (e.g. no 10-bit output on this OS): don't keep asking.
    private var unavailable = Set<Bool>()
    private var warnedFormats = Set<OSType>()

    /// `label` names the user in the log ("rp", "film").
    init?(label: String = "rp") {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.label = label
        self.ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    /// SDR for 8-bit 4:2:0, HDR for 10-bit 4:2:0; nil for anything else (native frame kept).
    private static func mode(for pb: CVPixelBuffer) -> Mode? {
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return Mode(hdr: false)
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return Mode(hdr: true)
        default:
            return nil
        }
    }

    /// Returns the 4K frame (picture controls applied), or nil to fall back to the native frame.
    func upscale(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard let m = Self.mode(for: src) else {
            let f = CVPixelBufferGetPixelFormatType(src)
            if warnedFormats.insert(f).inserted {
                DiagLog.log("4K upscaling skipped: pixel format '\(pixelFormatName(f))' not 4:2:0 8/10-bit", label)
            }
            return nil
        }
        guard !unavailable.contains(m.hdr) else { return nil }
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        guard w > 0, h > 0 else { return nil }
        // Fit inside 3840×2160 keeping the shape (a 2.39:1 film becomes 3840×1608); frames
        // that are already that size or bigger (4K, wide 3D side-by-side) are left alone.
        let scale = min(3840.0 / Double(w), 2160.0 / Double(h))
        guard scale > 1.05 else { return nil }
        let oW = Int((Double(w) * scale).rounded()) & ~1
        let oH = Int((Double(h) * scale).rounded()) & ~1

        if scaler == nil || m != mode || w != inW || h != inH || oW != outW || oH != outH {
            guard setup(m, inW: w, inH: h, outW: oW, outH: oH) else { return nil }
        }
        guard let scaler, let inputTexture,
              let out = dequeue().map({ carryOver(from: src, to: $0, m) }),
              let outputTexture = ioSurfaceTexture(from: out, format: m.textureOut, usage: outputTextureUsage),
              let command = commandQueue.makeCommandBuffer() else { return nil }

        // 1) YUV → RGB at native resolution, with the picture controls. Core Image reads the
        //    buffer's colour tags. Its origin is bottom-left but a Metal texture's is top-left,
        //    so flip vertically or the frame comes out upside down.
        let adjusted = PictureFilter.apply(PictureAdjustments.shared.current, to: CIImage(cvPixelBuffer: src))
        let image = adjusted.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        ciContext.render(image,
                         to: inputTexture,
                         commandBuffer: command,
                         bounds: CGRect(x: 0, y: 0, width: w, height: h),
                         colorSpace: m.colorSpace)

        // 2) MetalFX spatial upscale to 4K.
        scaler.colorTexture = inputTexture
        scaler.outputTexture = outputTexture
        scaler.encode(commandBuffer: command)

        command.commit()
        command.waitUntilCompleted()   // the IOSurface must hold the frame before it goes downstream
        PictureProcessor.markApplied(out)
        return out
    }

    private func setup(_ m: Mode, inW: Int, inH: Int, outW: Int, outH: Int) -> Bool {
        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inW
        desc.inputHeight = inH
        desc.outputWidth = outW
        desc.outputHeight = outH
        desc.colorTextureFormat = m.textureIn
        desc.outputTextureFormat = m.textureOut
        // Both modes hand MetalFX gamma/PQ-encoded values, not linear light.
        desc.colorProcessingMode = .perceptual
        guard let scaler = desc.makeSpatialScaler(device: device) else {
            unavailable.insert(m.hdr)
            DiagLog.log("MetalFX spatial scaler unavailable for \(m.label); showing native frames", label)
            return false
        }

        let inDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: m.textureIn, width: inW, height: inH, mipmapped: false)
        inDesc.usage = [.shaderRead, .shaderWrite, .renderTarget, scaler.colorTextureUsage]
        inDesc.storageMode = .private
        guard let input = device.makeTexture(descriptor: inDesc) else { return false }

        guard makePool(width: outW, height: outH, format: m.bufferFormat) else { return false }

        self.mode = m
        self.scaler = scaler
        self.inputTexture = input
        self.outputTextureUsage = [.shaderRead, .shaderWrite, scaler.outputTextureUsage]
        self.inW = inW; self.inH = inH; self.outW = outW; self.outH = outH
        DiagLog.log("4K upscaling on (\(m.label)): \(inW)x\(inH) → \(outW)x\(outH) (MetalFX spatial)", label)
        return true
    }

    private func makePool(width: Int, height: Int, format: OSType) -> Bool {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        var p: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
            attrs as CFDictionary, &p)
        pool = p
        return status == kCVReturnSuccess && p != nil
    }

    /// The source's attachments (pixel aspect, HDR mastering data…) minus the clean aperture,
    /// which describes the source size, then colour tags for what was rendered.
    private func carryOver(from src: CVPixelBuffer, to pb: CVPixelBuffer, _ m: Mode) -> CVPixelBuffer {
        CVBufferPropagateAttachments(src, pb)
        CVBufferRemoveAttachment(pb, kCVImageBufferCleanApertureKey)
        CVBufferRemoveAttachment(pb, kCVImageBufferYCbCrMatrixKey)
        return tagged(pb, m)
    }

    /// Colour tags matching what was rendered: BT.709 for SDR, BT.2020 + PQ for HDR.
    private func tagged(_ pb: CVPixelBuffer, _ m: Mode) -> CVPixelBuffer {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                              m.hdr ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
                              .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                              m.hdr ? kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_709_2,
                              .shouldPropagate)
        return pb
    }

    private func dequeue() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess else { return nil }
        return pb
    }

    private func ioSurfaceTexture(from pb: CVPixelBuffer, format: MTLPixelFormat, usage: MTLTextureUsage) -> MTLTexture? {
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: CVPixelBufferGetWidth(pb),
            height: CVPixelBufferGetHeight(pb),
            mipmapped: false)
        desc.usage = usage
        desc.storageMode = .shared     // IOSurface-backed textures are CPU-accessible
        return device.makeTexture(descriptor: desc, iosurface: surface, plane: 0)
    }
}
#endif
