import Foundation
import CoreBluetooth
import Combine

/// The link's fast-changing numbers (see `BassLink.stats`). Main thread only.
final class BassLinkStats: ObservableObject {
    @Published private(set) var packetsSent = 0
    @Published private(set) var packetsDropped = 0
    @Published private(set) var sendQueuePeak = 0
    @Published private(set) var receiverBufferFill = 0
    @Published private(set) var receiverUnderruns = 0
    @Published private(set) var receiverDropped = 0

    func setLink(sent: Int, dropped: Int, queuePeak: Int) {
        if packetsSent != sent { packetsSent = sent }
        if packetsDropped != dropped { packetsDropped = dropped }
        if sendQueuePeak != queuePeak { sendQueuePeak = queuePeak }
    }

    func setReceiver(fill: Int, dropped: Int, underruns: Int) {
        if receiverBufferFill != fill { receiverBufferFill = fill }
        if receiverDropped != dropped { receiverDropped = dropped }
        if receiverUnderruns != underruns { receiverUnderruns = underruns }
    }
}

/// BLE central that streams bass packets to the ESP32 receiver.
///
/// GATT layout (must match firmware/esp32-bass-receiver):
///   Service  7A3B0001-2C4D-4E5F-8A9B-0C1D2E3F4A5B
///   Audio    7A3B0002-…  write-without-response, 47-byte packets from BassExtractor
///   Config   7A3B0003-…  write: [u16 LE extraDelayMs][u8 mute]
///   Status   7A3B0004-…  notify: [u16 LE bufferFillSamples][u16 LE dropped][u16 LE underruns]
final class BassLink: NSObject, ObservableObject {
    enum State: String { case off, scanning, connecting, connected }

    static let serviceUUID = CBUUID(string: "7A3B0001-2C4D-4E5F-8A9B-0C1D2E3F4A5B")
    static let audioUUID   = CBUUID(string: "7A3B0002-2C4D-4E5F-8A9B-0C1D2E3F4A5B")
    static let configUUID  = CBUUID(string: "7A3B0003-2C4D-4E5F-8A9B-0C1D2E3F4A5B")
    static let statusUUID  = CBUUID(string: "7A3B0004-2C4D-4E5F-8A9B-0C1D2E3F4A5B")

    @Published private(set) var state: State = .off
    @Published private(set) var peripheralName: String?
    /// Packet counters and the receiver's status. They change several times a second while a
    /// film plays, so they are published by `stats`, not by this object: `BassLink` is an
    /// environment object of the root and player views, and every change to it redrew both on
    /// the main thread, where the video frame loop also runs. Views that show these numbers
    /// wrap them in `BassStatsReader`.
    let stats = BassLinkStats()
    var packetsSent: Int { stats.packetsSent }
    var packetsDropped: Int { stats.packetsDropped }
    /// Most packets ever waiting to be sent since the link came up (5 to 6 is normal).
    var sendQueuePeak: Int { stats.sendQueuePeak }
    var receiverBufferFill: Int { stats.receiverBufferFill }
    var receiverUnderruns: Int { stats.receiverUnderruns }
    var receiverDropped: Int { stats.receiverDropped }

    /// Extra delay the receiver adds before playing, to line the bass up with the picture.
    @Published var extraDelayMs: Int = 0 {
        didSet {
            let clamped = max(0, min(400, extraDelayMs))
            if extraDelayMs != clamped {
                extraDelayMs = clamped
            }
            UserDefaults.standard.set(clamped, forKey: Self.extraDelayKey)
            queue.async { [weak self] in
                guard let self, self.cfgDelayMs != clamped else { return }
                self.cfgDelayMs = clamped
                self.pushConfigOnQueue()
            }
        }
    }
    @Published var muted = false {
        didSet {
            let m = muted
            queue.async { [weak self] in
                guard let self else { return }
                self.cfgMuted = m
                self.pushConfigOnQueue()
            }
        }
    }
    /// Sub level in dB (0 = as mixed). Applied in the app, before the packets go out, so it
    /// needs no receiver change; above 0 loud passages are soft-limited.
    @Published var levelDb: Double = 0 {
        didSet {
            let clamped = max(-12.0, min(12.0, levelDb.isFinite ? levelDb : 0))
            if levelDb != clamped {
                levelDb = clamped
            }
            BassLevel.linear = Float(pow(10, clamped / 20))
            UserDefaults.standard.set(clamped, forKey: Self.levelDbKey)
        }
    }
    static let levelSteps: [Double] = Array(stride(from: -12.0, through: 12.0, by: 2.0))
    static func levelLabel(_ db: Double) -> String {
        db == 0 ? "0 dB (as mixed)" : String(format: "%+.0f dB", db)
    }

    private static let extraDelayKey = "bass.extraDelayMs"
    private static let levelDbKey = "bass.levelDb"
    private static let lastPeripheralKey = "bass.lastPeripheralUUID"

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var audioChar: CBCharacteristic?
    private var configChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?
    private let queue = DispatchQueue(label: "bass.ble", qos: .userInteractive)
    private var shouldRun = false
    private var triedSavedReconnect = false
    private var connectTimeout: DispatchWorkItem?
    /// The last device wasn't a usable receiver: wait before scanning finds it again.
    private var rejectedDevice = false
    // Queue-confined mirrors of the published state, so the 50 Hz send path and config pushes
    // never touch main-actor properties and SwiftUI is updated at most ~4 times a second.
    private var linkUp = false
    private var cfgDelayMs = 0
    private var cfgMuted = false
    private var lastLoggedState: State = .off
    private var sentCount = 0
    private var droppedCount = 0
    private var flushScheduled = false

    // Packets arrive in bursts: the engine tap hands over 100 ms of audio at a time, which is
    // five 20 ms packets at once. CoreBluetooth takes one write-without-response and then
    // reports "not ready" until its delegate has run on this same queue, so pushing a burst
    // straight through sent one packet and lost four (seen on the headset, 2026-11-20). The
    // packets wait here instead and leave one per 20 ms, which is also the steady stream the
    // receiver's jitter buffer and drift control are built for.
    private var outbox: [Data] = []
    private var outboxHead = 0
    private var outboxCount: Int { outbox.count - outboxHead }
    private var outboxPeak = 0
    private var pendingRetry = false
    private var pacer: DispatchSourceTimer?
    private var idleTicks = 0
    private static let packetIntervalMs = 20
    private static let outboxLimit = 15      // 300 ms; anything older is too late to be worth playing
    private static let catchUpDepth = 7      // one burst leaves at most about 6 waiting
    private static let idleTicksToStop = 50  // 1 s with nothing to send: paused or finished

    override init() {
        super.init()
        let savedDelay = UserDefaults.standard.integer(forKey: Self.extraDelayKey)
        let clampedDelay = max(0, min(400, savedDelay))
        extraDelayMs = clampedDelay
        cfgDelayMs = clampedDelay
        cfgMuted = false

        let savedLevel = UserDefaults.standard.double(forKey: Self.levelDbKey)
        let clampedLevel = max(-12.0, min(12.0, savedLevel.isFinite ? savedLevel : 0))
        levelDb = clampedLevel
        BassLevel.linear = Float(pow(10, clampedLevel / 20))   // observers don't run in init
        central = CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionShowPowerAlertKey: true])
    }

    // MARK: - Control

    func start() {
        queue.async {
            self.shouldRun = true
            self.triedSavedReconnect = false
            self.connectOrScan()
        }
    }

    func stop() {
        queue.async {
            self.shouldRun = false
            self.central.stopScan()
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
            self.cleanup()
            self.setState(.off)
        }
    }

    /// Called on the audio thread by BassExtractor. Hop to the BLE queue; never block the renderer.
    func send(_ packet: Data) {
        queue.async { [weak self] in
            guard let self, self.linkUp, self.peripheral != nil, self.audioChar != nil else { return }
            self.outbox.append(packet)
            if self.outboxCount > Self.outboxLimit {
                // The link can't keep up. Drop the oldest audio so the bass stays near real time;
                // stalling the renderer is not an option.
                let excess = self.outboxCount - Self.outboxLimit
                self.dropOldestFromOutbox(excess)
                self.droppedCount += excess
            }
            self.outboxPeak = max(self.outboxPeak, self.outboxCount)
            if self.pacer == nil { self.startPacer() }
            self.scheduleCounterFlush()
        }
    }

    // MARK: - Paced sending (all on `queue`)

    private func clearOutbox() {
        outbox.removeAll(keepingCapacity: true)
        outboxHead = 0
    }

    private func dequeueOutbox() -> Data? {
        guard outboxHead < outbox.count else { return nil }
        let pkt = outbox[outboxHead]
        outboxHead += 1
        if outboxHead == outbox.count {
            outbox.removeAll(keepingCapacity: true)
            outboxHead = 0
        } else if outboxHead >= 32 {
            outbox.removeFirst(outboxHead)
            outboxHead = 0
        }
        return pkt
    }

    private func dropOldestFromOutbox(_ count: Int) {
        guard count > 0 else { return }
        outboxHead = min(outbox.count, outboxHead + count)
        if outboxHead == outbox.count {
            outbox.removeAll(keepingCapacity: true)
            outboxHead = 0
        } else if outboxHead >= 32 {
            outbox.removeFirst(outboxHead)
            outboxHead = 0
        }
    }

    private func startPacer() {
        idleTicks = 0
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(Self.packetIntervalMs), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.pacerTick() }
        pacer = t
        t.resume()
    }

    private func stopPacer() {
        pacer?.cancel()
        pacer = nil
    }

    private func pacerTick() {
        guard linkUp else { clearOutbox(); stopPacer(); return }
        if outboxCount == 0 {
            idleTicks += 1
            if idleTicks >= Self.idleTicksToStop { stopPacer() }
            return
        }
        idleTicks = 0
        sendQueued(upTo: outboxCount > Self.catchUpDepth ? 2 : 1)
    }

    private func sendQueued(upTo budget: Int) {
        guard let p = peripheral, let c = audioChar else { return }
        var n = 0
        var blocked = false
        while n < budget, outboxCount > 0 {
            guard p.canSendWriteWithoutResponse else {
                blocked = true
                break
            }
            if let pkt = dequeueOutbox() {
                p.writeValue(pkt, for: c, type: .withoutResponse)
                n += 1
            }
        }
        pendingRetry = blocked
        if n > 0 {
            sentCount += n
            scheduleCounterFlush()
        }
    }

    // MARK: - Internals

    private func connectOrScan() {
        guard shouldRun, central.state == .poweredOn, peripheral == nil else { return }
        if !triedSavedReconnect,
           let uuidStr = UserDefaults.standard.string(forKey: Self.lastPeripheralKey),
           let uuid = UUID(uuidString: uuidStr),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            triedSavedReconnect = true
            DiagLog.log("reconnecting to saved receiver \(known.name ?? uuidStr)", "bass")
            peripheral = known
            known.delegate = self
            setState(.connecting)
            central.connect(known, options: nil)
            scheduleConnectTimeout(for: known, seconds: 5)
            return
        }
        scanIfPossible()
    }

    private func scanIfPossible() {
        guard shouldRun, central.state == .poweredOn, peripheral == nil else { return }
        setState(.scanning)
        central.scanForPeripherals(withServices: [Self.serviceUUID], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    private func scheduleConnectTimeout(for target: CBPeripheral, seconds: Int) {
        connectTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.peripheral === target, !self.linkUp else { return }
            DiagLog.log("connect/discovery timed out for \(target.name ?? target.identifier.uuidString); falling back to scan", "bass")
            self.central.cancelPeripheralConnection(target)
            self.cleanup()
            if self.shouldRun { self.scanIfPossible() } else { self.setState(.off) }
        }
        connectTimeout = item
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }

    /// Must be called on `queue`.
    private func pushConfigOnQueue() {
        guard let p = peripheral, let c = configChar else { return }
        var d = Data(count: 3)
        let delay = UInt16(clamping: max(0, cfgDelayMs))
        let muteByte: UInt8 = cfgMuted ? 1 : 0
        d.withUnsafeMutableBytes { raw in
            raw[0] = UInt8(truncatingIfNeeded: delay)
            raw[1] = UInt8(truncatingIfNeeded: delay >> 8)
            raw[2] = muteByte
        }
        p.writeValue(d, for: c, type: .withResponse)
    }

    private func cleanup() {
        connectTimeout?.cancel()
        connectTimeout = nil
        peripheral?.delegate = nil
        peripheral = nil
        audioChar = nil
        configChar = nil
        statusChar = nil
        DispatchQueue.main.async { self.peripheralName = nil }
    }

    private func setState(_ s: State) {
        if s != lastLoggedState {
            lastLoggedState = s
            DiagLog.log("BLE \(s.rawValue)\(s == .connected ? " to \(peripheral?.name ?? "?")" : "")", "bass")
        }
        linkUp = s == .connected
        if s != .connected {
            sentCount = 0; droppedCount = 0; outboxPeak = 0
            clearOutbox()
            pendingRetry = false
            stopPacer()
            scheduleCounterFlush()
        }
        DispatchQueue.main.async {
            self.state = s
            if s != .connected {
                self.stats.setReceiver(fill: 0, dropped: 0, underruns: 0)
            }
        }
    }

    /// Publish the packet counters at most every 250 ms instead of once per packet.
    private func scheduleCounterFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            let sent = self.sentCount, dropped = self.droppedCount, peak = self.outboxPeak
            DispatchQueue.main.async {
                self.stats.setLink(sent: sent, dropped: dropped, queuePeak: peak)
            }
        }
    }
}

extension BassLink: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DiagLog.log("Bluetooth state \(central.state.rawValue) (5 = powered on)", "bass")
        if central.state == .poweredOn {
            connectOrScan()
        } else {
            cleanup()
            setState(.off)
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard shouldRun, self.peripheral == nil else { return }
        DiagLog.log("found receiver \(peripheral.name ?? "?") RSSI \(RSSI)", "bass")
        self.peripheral = peripheral
        peripheral.delegate = self
        central.stopScan()
        setState(.connecting)
        central.connect(peripheral, options: nil)
        scheduleConnectTimeout(for: peripheral, seconds: 10)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        let maxLen = peripheral.maximumWriteValueLength(for: .withoutResponse)
        DiagLog.log("BLE connected to \(peripheral.name ?? "?"), maxWriteWithoutResponse=\(maxLen) B", "bass")
        if maxLen < 47 {
            DiagLog.log("WARNING: BLE max write-without-response is \(maxLen) B (< 47 B packet size); bass audio may drop", "bass")
        }
        DispatchQueue.main.async { self.peripheralName = peripheral.name }
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        DiagLog.log("connect failed: \(error?.localizedDescription ?? "?")", "bass")
        cleanup()
        if shouldRun { scanIfPossible() } else { setState(.off) }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        DiagLog.log("disconnected: \(error?.localizedDescription ?? "by us")", "bass")
        cleanup()
        if rejectedDevice {
            rejectedDevice = false
            setState(shouldRun ? .scanning : .off)
            queue.asyncAfter(deadline: .now() + .seconds(5)) { [weak self] in self?.scanIfPossible() }
            return
        }
        if shouldRun { scanIfPossible() } else { setState(.off) }
    }
}

extension BassLink: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        if let error {
            DiagLog.log("service discovery failed: \(error.localizedDescription)", "bass")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            DiagLog.log("BassSub service missing on \(peripheral.name ?? "?") — disconnecting", "bass")
            rejectedDevice = true
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.discoverCharacteristics([Self.audioUUID, Self.configUUID, Self.statusUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if let error {
            DiagLog.log("characteristic discovery failed: \(error.localizedDescription)", "bass")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        for c in service.characteristics ?? [] {
            switch c.uuid {
            case Self.audioUUID: audioChar = c
            case Self.configUUID: configChar = c
            case Self.statusUUID:
                statusChar = c
                peripheral.setNotifyValue(true, for: c)
            default: break
            }
        }
        if audioChar != nil {
            connectTimeout?.cancel()
            connectTimeout = nil
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastPeripheralKey)
            setState(.connected)
            pushConfigOnQueue()
        } else {
            DiagLog.log("BassSub audio characteristic missing on \(peripheral.name ?? "?") — disconnecting", "bass")
            rejectedDevice = true
            central.cancelPeripheralConnection(peripheral)
        }
    }

    /// CoreBluetooth can take another write. Normally the 20 ms pacer does the sending; this
    /// steps in right after a "not ready" tick (`pendingRetry`) or when packets have piled up,
    /// so the backlog drains instead of ending in dropped audio.
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard peripheral === self.peripheral else { return }
        if pendingRetry || outboxCount > Self.catchUpDepth {
            pendingRetry = false
            sendQueued(upTo: 1)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        guard characteristic.uuid == Self.statusUUID, let d = characteristic.value, d.count >= 6 else { return }
        let fill = Int(UInt16(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt16.self) }))
        let dropped = Int(UInt16(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self) }))
        let underruns = Int(UInt16(littleEndian: d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self) }))
        DispatchQueue.main.async {
            self.stats.setReceiver(fill: fill, dropped: dropped, underruns: underruns)
        }
    }
}
