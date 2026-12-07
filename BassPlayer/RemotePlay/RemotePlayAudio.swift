import Foundation
import AVFoundation
import os

/// Plays the console's audio (Opus decoded to 16-bit PCM by chiaki) with as little delay as is
/// safe: a short jitter buffer feeds an `AVAudioSourceNode`, and the buffer is trimmed whenever
/// it grows (Wi-Fi bursts), so the sound never drifts behind the picture. The mixer is tapped
/// for the subwoofer exactly like the film player does (`BassExtractor` → `BassLink`).
final class RemotePlayAudio: @unchecked Sendable {
    private let engineLock = NSLock()
    private var engine: AVAudioEngine?
    private var source: AVAudioSourceNode?
    private var format: AVAudioFormat?
    private var configObserver: NSObjectProtocol?
    private var previousIOBufferDuration: TimeInterval?
    private let ring = PCMRing()
    private let extractor = BassExtractor()
    private weak var bassLink: BassLink?
    private var tapInstalled = false
    private var _channels = 2
    private var _sampleRate: Double = 48_000

    /// Jitter buffer: start playing at `startMs`, trim back to `trimToMs` above `maxMs`.
    /// Covers the headset's ~10 ms IO quantum, the mixer tap's 512-frame pulls and Wi-Fi jitter.
    var startMs: Double = 80
    var maxMs: Double = 240
    var trimToMs: Double = 120
    /// After an underrun, resume once this much is buffered again (less than `startMs`, so the
    /// gap is short).
    var resumeMs: Double = 50

    init(bassLink: BassLink?) {
        self.bassLink = bassLink
        extractor.onPacket = { [weak bassLink] packet in bassLink?.send(packet) }
    }

    deinit {
        stop()
    }

    /// Locked snapshot of audio buffer stats for the UI/stats timer.
    func statsSnapshot() -> (bufferedMs: Int, underruns: Int, trims: Int) {
        ring.snapshot()
    }

    /// Buffered audio in milliseconds and the number of underruns/trims so far (thread-safe).
    var bufferedMs: Double { Double(ring.snapshot().bufferedMs) }
    var underruns: Int { ring.snapshot().underruns }
    var trims: Int { ring.snapshot().trims }

    /// Called on chiaki's thread when the format is known (before the first frame).
    func configure(channels: Int, sampleRate: Double) {
        let ch = max(1, min(8, channels))
        let rate = sampleRate > 0 ? sampleRate : 48_000
        engineLock.lock()
        if engine != nil, ch == _channels, rate == _sampleRate {
            engineLock.unlock()
            return
        }
        stopLocked(restoreIOBuffer: false)
        _channels = ch
        _sampleRate = rate
        ring.reset(
            capacity: Int(rate) * ch,
            channels: ch,
            sampleRate: rate,
            startThreshold: Int(rate * startMs / 1000) * ch,
            resumeThreshold: Int(rate * resumeMs / 1000) * ch,
            maxFill: Int(rate * maxMs / 1000) * ch,
            trimTo: Int(rate * trimToMs / 1000) * ch
        )

        let session = AVAudioSession.sharedInstance()
        if previousIOBufferDuration == nil {
            previousIOBufferDuration = session.preferredIOBufferDuration
        }
        try? session.setPreferredIOBufferDuration(0.005)

        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(ch)) else {
            engineLock.unlock()
            return
        }
        let ring = self.ring
        let node = AVAudioSourceNode(format: format) { _, _, frameCount, abl -> OSStatus in
            ring.read(into: UnsafeMutableAudioBufferListPointer(abl), frames: Int(frameCount))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            engineLock.unlock()
            DiagLog.log("audio engine failed to start: \(error.localizedDescription)", "rp")
            return
        }
        self.engine = engine
        self.source = node
        self.format = format
        installBassTapLocked(on: engine)
        self.configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
        let ioMs = Int(session.ioBufferDuration * 1000)
        engineLock.unlock()
        DiagLog.log("audio: \(ch) ch, \(Int(rate)) Hz, IO buffer \(ioMs) ms", "rp")
    }

    /// Interleaved 16-bit samples from chiaki's thread.
    func push(_ pcm: UnsafeBufferPointer<Int16>, frames: Int) {
        ring.write(pcm, frames: frames)
    }

    func stop() {
        engineLock.lock()
        stopLocked(restoreIOBuffer: true)
        engineLock.unlock()
    }

    private func stopLocked(restoreIOBuffer: Bool) {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        if let engine {
            if tapInstalled { engine.mainMixerNode.removeTap(onBus: 0) }
            engine.stop()
        }
        tapInstalled = false
        engine = nil
        source = nil
        format = nil
        if restoreIOBuffer, let prev = previousIOBufferDuration {
            try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(prev)
            previousIOBufferDuration = nil
        }
    }

    private func handleConfigurationChange() {
        engineLock.lock()
        guard let engine, let source, let format else {
            engineLock.unlock()
            return
        }
        if tapInstalled {
            engine.mainMixerNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            installBassTapLocked(on: engine)
            engineLock.unlock()
            DiagLog.log("audio engine restarted after route change", "rp")
        } catch {
            engineLock.unlock()
            DiagLog.log("audio engine restart failed after route change: \(error.localizedDescription)", "rp")
        }
    }

    private func installBassTapLocked(on engine: AVAudioEngine) {
        guard bassLink != nil else { return }
        let mixer = engine.mainMixerNode
        let format = mixer.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return }
        let extractor = self.extractor
        extractor.configure(sampleRate: format.sampleRate, channels: Int(format.channelCount), interleaved: format.isInterleaved)
        mixer.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, _ in
            let f = buffer.format
            if f.sampleRate != extractor.sampleRate || Int(f.channelCount) != extractor.channels || f.isInterleaved != extractor.interleaved {
                extractor.configure(sampleRate: f.sampleRate, channels: Int(f.channelCount), interleaved: f.isInterleaved)
            }
            extractor.process(bufferList: buffer.mutableAudioBufferList, frames: Int(buffer.frameLength))
        }
        tapInstalled = true
    }
}

/// Interleaved float ring buffer shared by chiaki's audio thread and the render thread.
private final class PCMRing: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private var buf: [Float] = []
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var playing = false
    private var channels = 2
    private var sampleRate: Double = 48_000
    private var startThreshold = 0
    private var resumeThreshold = 0
    private var maxFill = 0
    private var trimTo = 0
    private var startedOnce = false
    private var underruns = 0
    private var trims = 0

    func reset(capacity: Int, channels: Int, sampleRate: Double,
               startThreshold: Int, resumeThreshold: Int, maxFill: Int, trimTo: Int) {
        lock.lock()
        buf = [Float](repeating: 0, count: max(1, capacity))
        readIndex = 0; writeIndex = 0; count = 0; playing = false; startedOnce = false
        self.channels = max(1, channels)
        self.sampleRate = sampleRate > 0 ? sampleRate : 48_000
        self.startThreshold = startThreshold
        self.resumeThreshold = resumeThreshold
        self.maxFill = maxFill
        self.trimTo = trimTo
        lock.unlock()
    }

    func snapshot() -> (bufferedMs: Int, underruns: Int, trims: Int) {
        lock.lock()
        let ms = Int(Double(count) / Double(max(1, channels)) / sampleRate * 1000)
        let u = underruns
        let t = trims
        lock.unlock()
        return (ms, u, t)
    }

    func write(_ pcm: UnsafeBufferPointer<Int16>, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        let cap = buf.count
        guard cap > 1 else { return }
        let n = min(frames * channels, pcm.count)
        for i in 0..<n {
            buf[writeIndex] = Float(pcm[i]) / 32768
            writeIndex = (writeIndex + 1) % cap
        }
        count += n
        if count > cap {
            // Overflow: keep the newest second.
            readIndex = (readIndex + (count - cap)) % cap
            count = cap
        }
        if maxFill > 0, count > maxFill {
            // Burst after a Wi-Fi hiccup: drop the oldest audio so the delay stays small.
            let drop = (count - trimTo) / max(1, channels) * max(1, channels)
            readIndex = (readIndex + drop) % cap
            count -= drop
            trims += 1
        }
        let arm = startedOnce ? max(1, resumeThreshold) : startThreshold
        if !playing, count >= arm { playing = true; startedOnce = true }
    }

    func read(into abl: UnsafeMutableAudioBufferListPointer, frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        let ch = channels
        let cap = buf.count
        let available = playing ? count / max(1, ch) : 0
        let n = min(frames, available)
        for f in 0..<frames {
            for c in 0..<abl.count {
                guard let data = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                if f < n, c < ch {
                    data[f] = buf[(readIndex + f * ch + c) % cap]
                } else {
                    data[f] = 0
                }
            }
        }
        if n > 0 {
            readIndex = (readIndex + n * ch) % cap
            count -= n * ch
        }
        if playing && n < frames {
            underruns += 1
            playing = count >= max(1, resumeThreshold)   // short refill before playing again
        }
    }
}
