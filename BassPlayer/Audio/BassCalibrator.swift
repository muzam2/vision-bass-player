import Foundation
import AVFoundation
import Combine
import Darwin
import os

/// Synthesizes subwoofer test tones (50 Hz / 80 Hz) and a synchronized headset-click + BLE-thump
/// pulse so the user can check level and dial in `bass.leadMs` / `extraDelayMs` interactively.
@MainActor
final class BassCalibrator: ObservableObject {
    enum Mode: Equatable {
        case idle
        case testTone(hz: Double)
        case syncPulse
    }

    static let toneGainRange: ClosedRange<Double> = 0.1...0.8

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var liveLevelDb: Float = -60
    @Published var toneGain: Double = 0.35 {
        didSet {
            let clamped = max(Self.toneGainRange.lowerBound, min(Self.toneGainRange.upperBound, toneGain.isFinite ? toneGain : 0.35))
            if toneGain != clamped {
                toneGain = clamped
            }
            runtime.setToneGain(Float(clamped))
        }
    }

    private weak var defaultBassLink: BassLink?
    private let runtime = Runtime()
    private var muteCancellable: AnyCancellable?

    init(bassLink: BassLink? = nil) {
        self.defaultBassLink = bassLink
        runtime.setToneGain(Float(toneGain))
    }

    deinit {
        runtime.stop()
    }

    func startTone(hz: Double, bassLink: BassLink? = nil) {
        stop()
        let link = bassLink ?? defaultBassLink ?? BassLinkHolder.shared
        bindMute(link)
        mode = .testTone(hz: hz)
        DiagLog.log("calibrator: start \(Int(hz)) Hz test tone", "bass")
        runtime.startTone(hz: hz, link: link) { [weak self] db in
            Task { @MainActor [weak self] in
                guard let self, self.mode != .idle else { return }
                if abs(self.liveLevelDb - db) > 0.25 {
                    self.liveLevelDb = db
                }
            }
        }
    }

    func startSync(leadMs: Int, bassLink: BassLink? = nil) {
        stop()
        let link = bassLink ?? defaultBassLink ?? BassLinkHolder.shared
        bindMute(link)
        let clampedLead = max(BassRouteProfiles.leadRange.lowerBound, min(BassRouteProfiles.leadRange.upperBound, leadMs))
        mode = .syncPulse
        DiagLog.log("calibrator: start click+thump sync (lead=\(clampedLead) ms)", "bass")
        runtime.startSync(leadMs: clampedLead, link: link) { [weak self] db in
            Task { @MainActor [weak self] in
                guard let self, self.mode != .idle else { return }
                if abs(self.liveLevelDb - db) > 0.25 {
                    self.liveLevelDb = db
                }
            }
        }
    }

    func updateLeadMs(_ ms: Int) {
        let clamped = max(BassRouteProfiles.leadRange.lowerBound, min(BassRouteProfiles.leadRange.upperBound, ms))
        runtime.setLeadMs(clamped)
    }

    func stop() {
        let wasActive = mode != .idle
        muteCancellable = nil
        runtime.stop()
        if mode != .idle {
            mode = .idle
        }
        if liveLevelDb != -60 {
            liveLevelDb = -60
        }
        if wasActive {
            DiagLog.log("calibrator: stopped", "bass")
        }
    }

    private func bindMute(_ link: BassLink?) {
        guard let link else {
            runtime.setMuted(false)
            muteCancellable = nil
            return
        }
        runtime.setMuted(link.muted)
        muteCancellable = link.$muted.sink { [runtime] isMuted in
            runtime.setMuted(isMuted)
        }
    }

    // MARK: - Thread-safe audio & packet runtime

    private final class Runtime: @unchecked Sendable {
        private struct Params {
            var generation: UInt64 = 0
            var toneGain: Float = 0.35
            var leadSeconds: Double = 0
            var muted: Bool = false
            var syncOriginSeconds: Double = 0
            var syncActive: Bool = false
        }

        private let paramsLock = OSAllocatedUnfairLock(initialState: Params())
        private let queue = DispatchQueue(label: "bass.calibrator", qos: .userInteractive)
        private let engineLock = NSLock()
        private var timer: DispatchSourceTimer?
        private var engine: AVAudioEngine?
        private var sourceNode: AVAudioSourceNode?

        /// A film's bass leaves this much after the sound it belongs to: the mixer tap hands over
        /// 100 ms at a time (see `BassLink`'s pacing). The test thump has to be as late, or the lead
        /// tuned here comes out 100 ms too short for films.
        private static let filmTapDelayMs: UInt64 = 100

        // Packetiser state (confined to `queue`, monotonic across runs).
        private var sequence: UInt16 = 0
        private var samplesEmitted: UInt64 = 0

        func setToneGain(_ gain: Float) {
            paramsLock.withLock { $0.toneGain = gain }
        }

        func setLeadMs(_ ms: Int) {
            paramsLock.withLock { $0.leadSeconds = Double(ms) / 1000.0 }
        }

        func setMuted(_ muted: Bool) {
            paramsLock.withLock { $0.muted = muted }
        }

        func startTone(hz: Double, link: BassLink?, onLevelDb: @escaping @Sendable (Float) -> Void) {
            stop()
            let gen = paramsLock.withLock { p -> UInt64 in
                p.generation &+= 1
                p.syncActive = false
                return p.generation
            }

            queue.async { [weak self] in
                guard let self else { return }
                guard self.paramsLock.withLock({ $0.generation }) == gen else { return }
                let phaseStep = 2.0 * Double.pi * hz / 1000.0
                var phase: Double = 0
                var fadeSamples = 0
                var samples = [Int16](repeating: 0, count: 20)
                var meterPeak: Float = 0
                var meterTicks = 0

                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
                t.setEventHandler { [weak self, weak link] in
                    guard let self else { return }
                    let p = self.paramsLock.withLock { $0 }
                    guard p.generation == gen else { return }
                    let level = BassLevel.linear

                    for i in 0..<20 {
                        let env: Float = fadeSamples < 20 ? Float(fadeSamples) / 20.0 : 1.0
                        fadeSamples += 1
                        let raw: Float = p.muted ? 0 : Float(sin(phase)) * p.toneGain * env
                        phase += phaseStep
                        if phase >= 2.0 * Double.pi { phase -= 2.0 * Double.pi }

                        let scaled = raw * level
                        let limited = scaled.isFinite ? Self.softLimit(scaled) : 0
                        let amp = abs(limited)
                        if amp > meterPeak { meterPeak = amp }
                        samples[i] = Int16(clamping: Int((limited * 32767).rounded()))
                    }

                    let pkt = self.makePacket(samples: samples)
                    link?.send(pkt)

                    meterTicks += 1
                    if meterTicks >= 5 {
                        let db: Float = meterPeak > 1e-4 ? max(-60, 20 * log10(meterPeak)) : -60
                        meterPeak = 0
                        meterTicks = 0
                        onLevelDb(db)
                    }
                }
                self.timer = t
                t.resume()
            }
        }

        func startSync(leadMs: Int, link: BassLink?, onLevelDb: @escaping @Sendable (Float) -> Void) {
            stop()
            // Start with 500 ms of silent BLE packets so the receiver jitter buffer is primed
            // before beat 1 fires at elapsed = 1.000 s (and every 1.000 s thereafter).
            let now = Self.hostNowSeconds()
            let origin = now - 0.500
            let gen = paramsLock.withLock { p -> UInt64 in
                p.generation &+= 1
                p.leadSeconds = Double(leadMs) / 1000.0
                p.syncOriginSeconds = origin
                p.syncActive = true
                return p.generation
            }

            startClickEngine()

            queue.async { [weak self] in
                guard let self else { return }
                guard self.paramsLock.withLock({ $0.generation }) == gen else { return }
                var cycleSampleOffset: UInt64 = 500
                var samples = [Int16](repeating: 0, count: 20)
                var meterPeak: Float = 0
                var meterTicks = 0

                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(1))
                t.setEventHandler { [weak self, weak link] in
                    guard let self else { return }
                    let p = self.paramsLock.withLock { $0 }
                    guard p.generation == gen else { return }

                    // Guard against long OS timer hiccups drifting the BLE stream from the audio clock.
                    let expectedNow = p.syncOriginSeconds + Double(cycleSampleOffset) / 1000.0
                    let actualNow = Self.hostNowSeconds()
                    if abs(actualNow - expectedNow) > 0.03 {
                        let resyncedOrigin = actualNow - Double(cycleSampleOffset) / 1000.0
                        self.paramsLock.withLock { s in
                            if s.generation == gen {
                                s.syncOriginSeconds = resyncedOrigin
                            }
                        }
                    }

                    let level = BassLevel.linear
                    for i in 0..<20 {
                        let cycleMs = Int((cycleSampleOffset + UInt64(i) + 1000 - Self.filmTapDelayMs) % 1000)
                        let raw: Float
                        if !p.muted && cycleMs < 60 {
                            // 60 ms 50 Hz cosine-windowed (Hann) thump burst at t = 0 of each 1.0 s cycle.
                            let win = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(cycleMs) / 60.0))
                            raw = Float(sin(2.0 * Double.pi * 50.0 * Double(cycleMs) / 1000.0) * win) * p.toneGain
                        } else {
                            raw = 0
                        }
                        let scaled = raw * level
                        let limited = scaled.isFinite ? Self.softLimit(scaled) : 0
                        let amp = abs(limited)
                        if amp > meterPeak { meterPeak = amp }
                        samples[i] = Int16(clamping: Int((limited * 32767).rounded()))
                    }

                    cycleSampleOffset += 20
                    let pkt = self.makePacket(samples: samples)
                    link?.send(pkt)

                    meterTicks += 1
                    if meterTicks >= 5 {
                        let db: Float = meterPeak > 1e-4 ? max(-60, 20 * log10(meterPeak)) : -60
                        meterPeak = 0
                        meterTicks = 0
                        onLevelDb(db)
                    }
                }
                self.timer = t
                t.resume()
            }
        }

        func stop() {
            paramsLock.withLock { p in
                p.generation &+= 1
                p.syncActive = false
            }
            queue.sync {
                timer?.cancel()
                timer = nil
            }
            stopClickEngine()
        }

        private func startClickEngine() {
            engineLock.lock()
            defer { engineLock.unlock() }

            do {
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                DiagLog.log("calibrator audio session activate failed: \(error.localizedDescription)", "bass")
            }

            let eng = AVAudioEngine()
            let hwRate = eng.outputNode.outputFormat(forBus: 0).sampleRate
            let sampleRate = hwRate > 0 ? hwRate : 48_000
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
                DiagLog.log("calibrator: failed to create audio format", "bass")
                return
            }

            let lock = paramsLock
            let node = AVAudioSourceNode(format: format) { _, timeStamp, frameCount, audioBufferList -> OSStatus in
                let p = lock.withLock { $0 }
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                guard p.syncActive else {
                    for buf in abl {
                        if let mData = buf.mData {
                            memset(mData, 0, Int(buf.mDataByteSize))
                        }
                    }
                    return noErr
                }

                let bufferStart: Double
                if timeStamp.pointee.mFlags.contains(.hostTimeValid), timeStamp.pointee.mHostTime != 0 {
                    bufferStart = AVAudioTime.seconds(forHostTime: timeStamp.pointee.mHostTime)
                } else {
                    bufferStart = Self.hostNowSeconds()
                }

                let origin = p.syncOriginSeconds
                let leadSec = p.leadSeconds
                let frames = Int(frameCount)
                let invSR = 1.0 / sampleRate
                let clickDuration = 0.010 // 10 ms 1 kHz click
                let rampDuration = 0.001  // 1 ms smooth fade-in/out

                for i in 0..<frames {
                    let elapsed = (bufferStart + Double(i) * invSR) - origin
                    let shifted = elapsed - leadSec
                    let sample: Float
                    if shifted >= 0.999 {
                        var phase = shifted.truncatingRemainder(dividingBy: 1.0)
                        if phase < 0 { phase += 1.0 }
                        if phase < clickDuration {
                            let env = min(1.0, min(phase / rampDuration, (clickDuration - phase) / rampDuration))
                            sample = Float(sin(2.0 * Double.pi * 1000.0 * phase) * 0.35 * env)
                        } else {
                            sample = 0
                        }
                    } else {
                        sample = 0
                    }

                    for buf in abl {
                        guard let ptr = buf.mData?.assumingMemoryBound(to: Float.self) else { continue }
                        let ch = Int(buf.mNumberChannels)
                        if ch <= 1 {
                            ptr[i] = sample
                        } else {
                            let base = i * ch
                            for c in 0..<ch {
                                ptr[base + c] = sample
                            }
                        }
                    }
                }
                return noErr
            }

            eng.attach(node)
            eng.connect(node, to: eng.mainMixerNode, format: format)
            eng.prepare()
            do {
                try eng.start()
                engine = eng
                sourceNode = node
            } catch {
                DiagLog.log("calibrator audio engine start failed: \(error.localizedDescription)", "bass")
                eng.stop()
                eng.detach(node)
            }
        }

        private func stopClickEngine() {
            engineLock.lock()
            let eng = engine
            let node = sourceNode
            engine = nil
            sourceNode = nil
            engineLock.unlock()

            if let eng {
                eng.stop()
                if let node {
                    eng.detach(node)
                }
            }
        }

        /// Builds a 47-byte BLE packet matching `BassExtractor`'s exact wire protocol.
        /// Must be called on `queue`.
        private func makePacket(samples: [Int16]) -> Data {
            let timestampMs = UInt32(truncatingIfNeeded: samplesEmitted)
            let seq = sequence
            var packet = Data(count: BassExtractor.packetSize)
            packet.withUnsafeMutableBytes { raw in
                raw[0] = BassExtractor.packetMagic
                raw[1] = UInt8(truncatingIfNeeded: seq)
                raw[2] = UInt8(truncatingIfNeeded: seq >> 8)
                raw[3] = UInt8(truncatingIfNeeded: timestampMs)
                raw[4] = UInt8(truncatingIfNeeded: timestampMs >> 8)
                raw[5] = UInt8(truncatingIfNeeded: timestampMs >> 16)
                raw[6] = UInt8(truncatingIfNeeded: timestampMs >> 24)
                for i in 0..<samples.count {
                    let u = UInt16(bitPattern: samples[i])
                    let off = BassExtractor.headerSize + i * 2
                    raw[off]     = UInt8(truncatingIfNeeded: u)
                    raw[off + 1] = UInt8(truncatingIfNeeded: u >> 8)
                }
            }
            sequence &+= 1
            samplesEmitted += UInt64(samples.count)
            return packet
        }

        @inline(__always)
        private static func hostNowSeconds() -> Double {
            AVAudioTime.seconds(forHostTime: mach_absolute_time())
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
    }
}
