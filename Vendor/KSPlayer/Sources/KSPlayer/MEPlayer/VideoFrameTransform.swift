//
//  VideoFrameTransform.swift
//  KSPlayer — Bass Player patch
//
//  An app-supplied pass over every hardware (CVPixelBuffer) video frame as it comes out of the
//  decoder (MEPlayerItemTrack, before the frame joins the output queue), so it is ready before
//  it is due and the display path (window, cinema frame sink, timestamped pump) does no extra
//  work. Bass Player uses it for picture adjustment. Returning nil keeps the original frame.
//  Called on the decode thread; the closure must be thread-safe.
//

import CoreVideo
import Foundation

public final class VideoFrameTransform: @unchecked Sendable {
    public static let shared = VideoFrameTransform()

    private let lock = NSLock()
    private var _transform: ((CVPixelBuffer) -> CVPixelBuffer?)?

    public var transform: ((CVPixelBuffer) -> CVPixelBuffer?)? {
        get { lock.lock(); defer { lock.unlock() }; return _transform }
        set { lock.lock(); _transform = newValue; lock.unlock() }
    }

    /// The frame to show: the transformed one, or the original when there is no transform or it
    /// declined.
    public func apply(_ pixelBuffer: CVPixelBuffer) -> CVPixelBuffer {
        guard let t = transform else { return pixelBuffer }
        return t(pixelBuffer) ?? pixelBuffer
    }
}
