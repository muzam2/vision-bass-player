import CoreImage
import CoreVideo
import Metal
import MetalFX
import os

/// Upscales a decoded Remote Play frame (PS5 maxes out at 1080p) to 4K with MetalFX spatial
/// upscaling, so the picture is sharper than the display's default bilinear stretch — on the
/// window and, more usefully, on the big cinema screen.
///
/// YUV→RGB is done by Core Image, which reads the buffer's own colour tags, so the colours are
/// always correct without a hand-written shader; MetalFX then does the edge-aware upscale. Any
/// failure returns `nil` and the caller shows the native frame, so the stream never breaks.
/// 10-bit (HDR) frames are left alone — the caller does not build an upscaler for the HDR codec,
/// and `upscale(_:)` also skips anything that is not 8-bit 4:2:0.
@available(visionOS 1.0, tvOS 27.1, iOS 16.0, macOS 13.0, *)
final class RemotePlayUpscaler {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext
    /// Keep the source's video encoding (BT.709 primaries and transfer) rather than converting to
    /// sRGB, and tag the output to match, so the window layer and the cinema's video material show
    /// the upscaled frame exactly as they show the native one (untagged RGB came out washed out).
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    private var scaler: MTLFXSpatialScaler?
    private var inputTexture: MTLTexture?
    private var pool: CVPixelBufferPool?
    private var outputTextureUsage: MTLTextureUsage = [.shaderRead, .shaderWrite]
    private var inW = 0, inH = 0, outW = 0, outH = 0
    private let targetHeight: Int
    private var warned = false
    private var warnedFormat = false

    init?(targetHeight: Int = 2160) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.commandQueue = queue
        self.targetHeight = targetHeight
        self.ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    }

    /// 8-bit 4:2:0 bi-planar only; HDR / 10-bit returns false so the native frame is kept.
    private func isUpscalable(_ pb: CVPixelBuffer) -> Bool {
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return true
        default:
            return false
        }
    }

    /// Returns a 4K BGRA pixel buffer, or nil to fall back to the native frame.
    func upscale(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        guard isUpscalable(src) else {
            if !warnedFormat {
                let f = CVPixelBufferGetPixelFormatType(src)
                let c = String(bytes: [UInt8((f >> 24) & 0xff), UInt8((f >> 16) & 0xff),
                                       UInt8((f >> 8) & 0xff), UInt8(f & 0xff)], encoding: .ascii) ?? "?"
                DiagLog.log("4K upscaling skipped: pixel format '\(c)' not 8-bit 4:2:0", "rp")
                warnedFormat = true
            }
            return nil
        }
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        guard w > 0, h > 0, h < targetHeight else { return nil }   // already >= target: leave it
        let oH = targetHeight
        let oW = ((w * oH / h) + 1) & ~1                           // keep aspect, even width

        if scaler == nil || w != inW || h != inH || oW != outW || oH != outH {
            guard setup(inW: w, inH: h, outW: oW, outH: oH) else { return nil }
        }
        guard let scaler, let inputTexture,
              let out = dequeue().map(tagged),
              let outputTexture = ioSurfaceTexture(from: out, usage: outputTextureUsage),
              let command = commandQueue.makeCommandBuffer() else { return nil }

        // 1) YUV → RGB at native resolution (Core Image reads the buffer's colour tags).
        // Core Image's origin is bottom-left but a Metal texture's is top-left, so rendering
        // straight in leaves the frame upside down; flip it vertically first.
        let image = CIImage(cvPixelBuffer: src)
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        ciContext.render(image,
                         to: inputTexture,
                         commandBuffer: command,
                         bounds: CGRect(x: 0, y: 0, width: w, height: h),
                         colorSpace: colorSpace)

        // 2) MetalFX spatial upscale to 4K.
        scaler.colorTexture = inputTexture
        scaler.outputTexture = outputTexture
        scaler.encode(commandBuffer: command)

        command.commit()
        command.waitUntilCompleted()   // the IOSurface must hold the frame before it goes downstream
        return out
    }

    private func setup(inW: Int, inH: Int, outW: Int, outH: Int) -> Bool {
        let desc = MTLFXSpatialScalerDescriptor()
        desc.inputWidth = inW
        desc.inputHeight = inH
        desc.outputWidth = outW
        desc.outputHeight = outH
        desc.colorTextureFormat = .bgra8Unorm
        desc.outputTextureFormat = .bgra8Unorm
        desc.colorProcessingMode = .perceptual
        guard let scaler = desc.makeSpatialScaler(device: device) else {
            if !warned { DiagLog.log("MetalFX spatial scaler unavailable; showing native frames", "rp"); warned = true }
            return false
        }

        let inDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: inW, height: inH, mipmapped: false)
        inDesc.usage = [.shaderRead, .shaderWrite, .renderTarget, scaler.colorTextureUsage]
        inDesc.storageMode = .private
        guard let input = device.makeTexture(descriptor: inDesc) else { return false }

        guard makePool(width: outW, height: outH) else { return false }

        self.scaler = scaler
        self.inputTexture = input
        self.outputTextureUsage = [.shaderRead, .shaderWrite, scaler.outputTextureUsage]
        self.inW = inW; self.inH = inH; self.outW = outW; self.outH = outH
        DiagLog.log("4K upscaling on: \(inW)x\(inH) → \(outW)x\(outH) (MetalFX spatial)", "rp")
        return true
    }

    private func makePool(width: Int, height: Int) -> Bool {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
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

    /// BT.709 primaries and transfer function, as the SDR source carries.
    private func tagged(_ pb: CVPixelBuffer) -> CVPixelBuffer {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        return pb
    }

    private func dequeue() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess else { return nil }
        return pb
    }

    private func ioSurfaceTexture(from pb: CVPixelBuffer, usage: MTLTextureUsage) -> MTLTexture? {
        guard let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: CVPixelBufferGetWidth(pb),
            height: CVPixelBufferGetHeight(pb),
            mipmapped: false)
        desc.usage = usage
        desc.storageMode = .shared     // IOSurface-backed textures are CPU-accessible
        return device.makeTexture(descriptor: desc, iosurface: surface, plane: 0)
    }
}
