//
//  VideoFrameTransform.swift
//  KSPlayer — Bass Player patch
//
//  An app-supplied pass over every hardware (CVPixelBuffer) video frame just before it is shown:
//  the display-link loop (window and the frame sink that feeds the cinema screen) and the
//  timestamped frame pump both call it. Bass Player uses it for picture adjustment. Returning
//  nil keeps the original frame. Called on the display-link thread or the frame-pump queue, so
//  the closure must be thread-safe and quick.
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
