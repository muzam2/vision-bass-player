import AVFoundation
import MediaToolbox

/// Installs an MTAudioProcessingTap on an AVPlayerItem's audio track and forwards the
/// decoded PCM to a `BassExtractor`. The tap is "post-effects" so we see the final mix.
///
/// Phase 2 note: with KSPlayer/FFmpeg the same `BassExtractor` is fed from an
/// AVAudioEngine tap instead; this file is the AVPlayer-specific glue.
final class BassTapProcessor {
    let extractor: BassExtractor
    private var isValidFormat = false

    init(extractor: BassExtractor) {
        self.extractor = extractor
    }

    /// Build an audio mix whose single input carries our tap. Attach it with `item.audioMix = mix`.
    func makeAudioMix(for audioTrack: AVAssetTrack) -> AVAudioMix? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            init: { _, clientInfo, tapStorageOut in
                guard let clientInfo else { return }
                // Retain self for the lifetime of the CoreAudio tap (released in finalize).
                tapStorageOut.pointee = Unmanaged<BassTapProcessor>.fromOpaque(clientInfo).retain().toOpaque()
            },
            finalize: { tap in
                Unmanaged<BassTapProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let me = Unmanaged<BassTapProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let asbd = format.pointee
                let valid = asbd.mFormatID == kAudioFormatLinearPCM
                    && (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                    && asbd.mBitsPerChannel == 32
                    && asbd.mSampleRate > 0
                    && asbd.mChannelsPerFrame > 0
                me.isValidFormat = valid
                guard valid else {
                    DiagLog.log("BassTapProcessor: unsupported format id=\(asbd.mFormatID) bits=\(asbd.mBitsPerChannel) flags=\(asbd.mFormatFlags) rate=\(asbd.mSampleRate)", "bass")
                    return
                }
                let nonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
                me.extractor.configure(sampleRate: asbd.mSampleRate,
                                       channels: Int(asbd.mChannelsPerFrame),
                                       interleaved: !nonInterleaved)
            },
            unprepare: { tap in
                let me = Unmanaged<BassTapProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                me.isValidFormat = false
            },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut)
                guard status == noErr else {
                    numberFramesOut.pointee = 0
                    return
                }
                let me = Unmanaged<BassTapProcessor>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                guard me.isValidFormat else { return }
                me.extractor.process(bufferList: bufferListInOut, frames: Int(numberFramesOut.pointee))
            }
        )

        var tapRef: MTAudioProcessingTap?
        let err = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tapRef)
        guard err == noErr, let tap = tapRef else {
            print("BassTapProcessor: MTAudioProcessingTapCreate failed (\(err))")
            return nil
        }

        let params = AVMutableAudioMixInputParameters(track: audioTrack)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }
}
