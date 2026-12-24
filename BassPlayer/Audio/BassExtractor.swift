import Foundation
import AVFoundation
import Darwin
import os

/// The user's sub level (Settings → Subwoofer, and the player's sub-level menu), as a linear
/// factor. Written on the main thread, read on the audio thread of every extractor (films,
/// YouTube, Remote Play), so it changes mid-film; a Float store is atomic on arm64.
enum BassLevel {
    nonisolated(unsafe) static var linear: Float = 1
}

/// Turns the film's full-rate audio into a tiny low-frequency stream for the subwoofer.
///
/// Pipeline (runs on the audio render thread):
///   mono (or LFE + attenuated mains for 5.1/7.1) → 4th-order Butterworth low-pass at `cutoffHz`
///   → fractionally interpolated decimation to `outputRate` Hz → soft limiter → Int16 →
///   20 ms packets handed to `onPacket`.
///
/// At 1 kHz / 16-bit mono that is 2 kB/s; a 20 ms packet is 47 bytes including header.
final class BassExtractor {
    // Public configuration (set before playback; not changed mid-stream).
    let outputRate: Double = 1000
    let samplesPerPacket = 20                  // 20 ms at 1 kHz
    var cutoffHz: Double = 120
    var gain: Float = 1.0

    /// Called with a complete wire packet. Invoked on the audio thread; keep it cheap.
    var onPacket: ((Data) -> Void)?

    // Stream format, set in configure().
    private(set) var sampleRate: Double = 48_000
    private(set) var channels: Int = 2
    private(set) var interleaved = false

    // DSP state.
    private var lpf1 = Biquad()
    private var lpf2 = Biquad()
    private var decimPhase: Double = 0
    private var decimStep: Double = 1000.0 / 48_000.0
    private var prevY: Float = 0

    // Diagnostics synchronized via OSAllocatedUnfairLock (updated once per render block, not per sample).
    private struct LockedStats {
        var buffers = 0
        var frames = 0
        var packets = 0
        var inputPeak: Float = 0
        var bassPeak: Float = 0
    }
    private let statsLock = OSAllocatedUnfairLock(initialState: LockedStats())

    var buffersProcessed: Int { statsLock.withLock { $0.buffers } }
    var framesProcessed: Int { statsLock.withLock { $0.frames } }
    var packetsEmitted: Int { statsLock.withLock { $0.packets } }

    struct Stats {
        var buffers = 0, frames = 0, packets = 0
        var inputPeakDb: Float = -120, bassPeakDb: Float = -120
    }

    /// Counters so far plus the peak levels since the previous call (which are then reset).
    func stats() -> Stats {
        func db(_ v: Float) -> Float { v > 1e-6 ? 20 * log10(v) : -120 }
        let snap = statsLock.withLock { s -> LockedStats in
            let copy = s
            s.inputPeak = 0
            s.bassPeak = 0
            return copy
        }
        return Stats(buffers: snap.buffers, frames: snap.frames, packets: snap.packets,
                     inputPeakDb: db(snap.inputPeak), bassPeakDb: db(snap.bassPeak))
    }

    // Packetiser state.
    private var pending = [Int16](repeating: 0, count: 20)
    private var pendingCount = 0
    private var sequence: UInt16 = 0
    private var samplesEmitted: UInt64 = 0

    static let packetMagic: UInt8 = 0xB5
    static let headerSize = 7                  // magic(1) + seq(2) + timestampMs(4)
    static let packetSize = headerSize + 20 * 2

    /// Mains attenuation relative to LFE in 5.1/7.1 bass management (-10 dB, matching +10 dB LFE spec).
    private static let surroundMainsGain: Float = 0.316

    func configure(sampleRate: Double, channels: Int, interleaved: Bool) {
        guard sampleRate > 0, sampleRate.isFinite else { return }
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        self.interleaved = interleaved
        decimStep = outputRate / sampleRate
        decimPhase = 0
        prevY = 0
        let clampedCutoff = max(1.0, min(cutoffHz, sampleRate * 0.45))
        // 4th-order Butterworth = two biquads with Q = 0.5412 and 1.3066.
        lpf1.setLowPass(sampleRate: sampleRate, cutoff: clampedCutoff, q: 0.54119610)
        lpf2.setLowPass(sampleRate: sampleRate, cutoff: clampedCutoff, q: 1.30656296)
        pendingCount = 0
        // Keep `sequence` and `samplesEmitted` monotonic across mid-stream format reconfigurations
        // so the receiver does not log ~65k false dropped packets.
    }

    /// Feed one render callback's worth of Float32 audio.
    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        guard abl.count > 0, frames > 0 else { return }

        var blockInputPeak: Float = 0
        var blockBassPeak: Float = 0
        var blockPackets = 0

        if interleaved {
            let stride = channels
            let neededBytes = frames * stride * MemoryLayout<Float>.stride
            guard Int(abl[0].mDataByteSize) >= neededBytes,
                  let base = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            if stride >= 6 {
                // True 5.1/7.1 bass management: LFE (ch 3) + averaged non-LFE channels at -10 dB.
                let mainsScale = Self.surroundMainsGain / Float(stride - 1)
                for i in 0..<frames {
                    let row = i * stride
                    let lfe = base[row + 3]
                    var mains: Float = 0
                    for c in 0..<stride where c != 3 { mains += base[row + c] }
                    push(lfe + mains * mainsScale,
                         inputPeak: &blockInputPeak, bassPeak: &blockBassPeak, packets: &blockPackets)
                }
            } else {
                let inv = 1 / Float(stride)
                for i in 0..<frames {
                    let row = i * stride
                    var x: Float = 0
                    for c in 0..<stride { x += base[row + c] }
                    push(x * inv,
                         inputPeak: &blockInputPeak, bassPeak: &blockBassPeak, packets: &blockPackets)
                }
            }
        } else {
            let chCount = abl.count
            let neededBytes = frames * MemoryLayout<Float>.stride
            if chCount >= 6 {
                // True 5.1/7.1 bass management: LFE (ch 3) + averaged non-LFE channels at -10 dB.
                let mainsScale = Self.surroundMainsGain / Float(chCount - 1)
                for i in 0..<frames {
                    var lfe: Float = 0
                    var mains: Float = 0
                    for c in 0..<chCount {
                        if Int(abl[c].mDataByteSize) >= neededBytes,
                           let p = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                            if c == 3 { lfe = p[i] } else { mains += p[i] }
                        }
                    }
                    push(lfe + mains * mainsScale,
                         inputPeak: &blockInputPeak, bassPeak: &blockBassPeak, packets: &blockPackets)
                }
            } else {
                let inv = 1 / Float(chCount)
                for i in 0..<frames {
                    var x: Float = 0
                    for c in 0..<chCount {
                        if Int(abl[c].mDataByteSize) >= neededBytes,
                           let p = abl[c].mData?.assumingMemoryBound(to: Float.self) {
                            x += p[i]
                        }
                    }
                    push(x * inv,
                         inputPeak: &blockInputPeak, bassPeak: &blockBassPeak, packets: &blockPackets)
                }
            }
        }

        statsLock.withLock { s in
            s.buffers &+= 1
            s.frames &+= frames
            s.packets &+= blockPackets
            if blockInputPeak > s.inputPeak { s.inputPeak = blockInputPeak }
            if blockBassPeak > s.bassPeak { s.bassPeak = blockBassPeak }
        }
    }

    @inline(__always)
    private static func softLimit(_ v: Float) -> Float {
        let knee: Float = 0.85
        let headroom: Float = 1.0 - knee
        let a = abs(v)
        if a <= knee { return v }
        let shaped = knee + headroom * tanhf((a - knee) / headroom)
        return v < 0 ? -shaped : shaped
    }

    @inline(__always)
    private func push(_ sample: Float, inputPeak: inout Float, bassPeak: inout Float, packets: inout Int) {
        let x = sample.isFinite ? sample : 0
        let a = abs(x)
        if a > inputPeak { inputPeak = a }
        var y = lpf2.process(lpf1.process(x))
        if !y.isFinite {
            lpf1.reset()
            lpf2.reset()
            y = 0
        }
        let b = abs(y)
        if b > bassPeak { bassPeak = b }
        decimPhase += decimStep
        if decimPhase >= 1 {
            let overshoot = decimPhase - 1
            decimPhase = overshoot
            // Linearly interpolate at the exact fractional crossing between prevY and y.
            let t = Float(max(0.0, min(1.0, 1.0 - overshoot / decimStep)))
            let interp = prevY + (y - prevY) * t
            let scaled = interp * gain * BassLevel.linear
            let limited = scaled.isFinite ? Self.softLimit(scaled) : 0
            let q = Int16(clamping: Int((limited * 32767).rounded()))
            emit(q, packets: &packets)
        }
        prevY = y
    }

    private func emit(_ s: Int16, packets: inout Int) {
        pending[pendingCount] = s
        pendingCount += 1
        if pendingCount == samplesPerPacket {
            flushPacket()
            packets &+= 1
        }
    }

    private func flushPacket() {
        let timestampMs = UInt32(truncatingIfNeeded: (samplesEmitted * 1000) / UInt64(outputRate))
        let seq = sequence
        let count = samplesPerPacket
        var packet = Data(count: Self.headerSize + count * 2)
        // Write byte-by-byte in little-endian order (header offsets 1, 3, 7+2i are unaligned).
        packet.withUnsafeMutableBytes { raw in
            raw[0] = Self.packetMagic
            raw[1] = UInt8(truncatingIfNeeded: seq)
            raw[2] = UInt8(truncatingIfNeeded: seq >> 8)
            raw[3] = UInt8(truncatingIfNeeded: timestampMs)
            raw[4] = UInt8(truncatingIfNeeded: timestampMs >> 8)
            raw[5] = UInt8(truncatingIfNeeded: timestampMs >> 16)
            raw[6] = UInt8(truncatingIfNeeded: timestampMs >> 24)
            for i in 0..<count {
                let u = UInt16(bitPattern: pending[i])
                let off = Self.headerSize + i * 2
                raw[off]     = UInt8(truncatingIfNeeded: u)
                raw[off + 1] = UInt8(truncatingIfNeeded: u >> 8)
            }
        }
        sequence &+= 1
        samplesEmitted += UInt64(count)
        pendingCount = 0
        onPacket?(packet)
    }
}

/// Direct-form-II transposed biquad (RBJ cookbook coefficients).
struct Biquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var z1: Float = 0, z2: Float = 0

    mutating func setLowPass(sampleRate: Double, cutoff: Double, q: Double) {
        let w0 = 2 * Double.pi * cutoff / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosw0 = cos(w0)
        let a0 = 1 + alpha
        b0 = Float(((1 - cosw0) / 2) / a0)
        b1 = Float((1 - cosw0) / a0)
        b2 = Float(((1 - cosw0) / 2) / a0)
        a1 = Float((-2 * cosw0) / a0)
        a2 = Float((1 - alpha) / a0)
        z1 = 0; z2 = 0
    }

    mutating func reset() {
        z1 = 0; z2 = 0
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}
