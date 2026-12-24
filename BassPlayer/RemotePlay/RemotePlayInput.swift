import Foundation
import GameController
import CoreHaptics
import ChiakiCore

/// Direction for a synthetic DualSense touchpad swipe (works even with resting-finger touches off).
enum TouchpadSwipeDirection: String, CaseIterable, Identifiable, Sendable {
    case up, down, left, right
    var id: String { rawValue }
    var label: String {
        switch self {
        case .up: return "Swipe Up"
        case .down: return "Swipe Down"
        case .left: return "Swipe Left"
        case .right: return "Swipe Right"
        }
    }
    var systemImage: String {
        switch self {
        case .up: return "arrow.up"
        case .down: return "arrow.down"
        case .left: return "arrow.left"
        case .right: return "arrow.right"
        }
    }
}

/// Game controller → Remote Play controller state, plus the console's rumble and adaptive
/// trigger effects back to the controller. A DualSense paired with the headset maps one to one
/// (touchpad and its click, Create, Options, PS); other extended gamepads get the face buttons,
/// sticks, triggers and menu buttons.
///
/// Input is read in the controller's value-changed handler on a private queue and sent to
/// chiaki immediately (chiaki batches it onto the network itself).
final class RemotePlayInput: @unchecked Sendable {
    private let queue = DispatchQueue(label: "rp.input", qos: .userInteractive)
    private weak var session: ChiakiSession?
    private var controller: GCController?
    private var observers: [NSObjectProtocol] = []
    private var _motionEnabled = false
    private var _triggerEffectsEnabled = true
    private var _touchesEnabled = false
    private var _combosEnabled = true
    private var _rumbleStrength: Float = 1.0
    private var _triggerStrength: Float = 1.0

    var motionEnabled: Bool {
        get { queue.sync { _motionEnabled } }
        set { queue.async { [weak self] in self?._motionEnabled = newValue } }
    }
    var triggerEffectsEnabled: Bool {
        get { queue.sync { _triggerEffectsEnabled } }
        set {
            queue.async { [weak self] in
                guard let self else { return }
                self._triggerEffectsEnabled = newValue
                if !newValue, let ds = self.controller?.extendedGamepad as? GCDualSenseGamepad {
                    ds.leftTrigger.setModeOff()
                    ds.rightTrigger.setModeOff()
                }
            }
        }
    }
    /// Forward finger positions on the touchpad. Off: only the touchpad click reaches the console
    /// (a resting thumb made games react on the owner's PS5).
    var touchesEnabled: Bool {
        get { queue.sync { _touchesEnabled } }
        set { queue.async { [weak self] in self?._touchesEnabled = newValue } }
    }
    /// DualSense button combos: Create+Options → PS (hold ≥0.6 s = long press), L3+R3 → recentre.
    var combosEnabled: Bool {
        get { queue.sync { _combosEnabled } }
        set {
            queue.async { [weak self] in
                guard let self else { return }
                self._combosEnabled = newValue
                if !newValue { self.resetCombosOnQueue() }
            }
        }
    }
    /// Rumble scaling (`0.0`, `0.5`, `1.0`).
    var rumbleStrength: Float {
        get { queue.sync { _rumbleStrength } }
        set {
            let clamped = max(0, min(1, newValue))
            queue.async { [weak self] in
                guard let self else { return }
                self._rumbleStrength = clamped
                if clamped <= 0 { self.rumble?.set(low: 0, high: 0) }
            }
        }
    }
    /// DualSense adaptive trigger resistance/amplitude scaling (`0.0`, `0.5`, `1.0`).
    var triggerStrength: Float {
        get { queue.sync { _triggerStrength } }
        set {
            let clamped = max(0, min(1, newValue))
            queue.async { [weak self] in
                guard let self else { return }
                self._triggerStrength = clamped
                if clamped <= 0, let ds = self.controller?.extendedGamepad as? GCDualSenseGamepad {
                    ds.leftTrigger.setModeOff()
                    ds.rightTrigger.setModeOff()
                }
            }
        }
    }

    // Touchpad bookkeeping (chiaki wants a 7-bit id per finger, new id per touch).
    private var nextTouchID: Int8 = 0
    private var touchIDs: [Int8] = [-1, -1]

    // Button-combo and synthetic input state (all confined to `queue`).
    private var psComboStart: TimeInterval?
    private var psComboLongFired = false
    private var psComboLongTimer: DispatchWorkItem?
    private var psComboSuppressUntilRelease = false
    private var lastRecentreChord = false
    private var lastRecentreFire: TimeInterval = 0
    private var syntheticPSHeld = false
    private var psPulseToken: UInt64 = 0
    private var syntheticTouch: rp_touch?
    private var swipeToken: UInt64 = 0

    // Battery tracking (confined to `queue`).
    private var lastBatteryPercent: Int?
    private var lastBatteryLow = false
    private var hasReportedBattery = false

    private var rumble: Rumble?

    /// Name of the controller in use, for the UI.
    private var _controllerName: String?
    var controllerName: String? { queue.sync { _controllerName } }
    private var _onControllerChange: ((String?) -> Void)?
    var onControllerChange: ((String?) -> Void)? {
        get { queue.sync { _onControllerChange } }
        set { queue.async { [weak self] in self?._onControllerChange = newValue } }
    }
    private var _onRecentre: (() -> Void)?
    var onRecentre: (() -> Void)? {
        get { queue.sync { _onRecentre } }
        set { queue.async { [weak self] in self?._onRecentre = newValue } }
    }
    private var _onBatteryChange: ((Int?, Bool) -> Void)?
    var onBatteryChange: ((Int?, Bool) -> Void)? {
        get { queue.sync { _onBatteryChange } }
        set { queue.async { [weak self] in self?._onBatteryChange = newValue } }
    }

    init() {}

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start(session: ChiakiSession) {
        queue.async { [weak self] in
            guard let self else { return }
            self.observers.forEach { NotificationCenter.default.removeObserver($0) }
            self.observers = []
            self.session = session
            let nc = NotificationCenter.default
            self.observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.pickControllerOnQueue() }
            })
            self.observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.pickControllerOnQueue() }
            })
            self.observers.append(nc.addObserver(forName: .GCControllerDidBecomeCurrent, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { self?.pickControllerOnQueue() }
            })
            self.pickControllerOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.observers.forEach { NotificationCenter.default.removeObserver($0) }
            self.observers = []
            self.detachOnQueue()
            self.session = nil
            self._controllerName = nil
            self._onControllerChange?(nil)
        }
    }

    private func pickControllerOnQueue() {
        let candidate = GCController.current?.extendedGamepad != nil ? GCController.current
            : GCController.controllers().first { $0.extendedGamepad != nil }
        guard candidate !== controller else { return }
        detachOnQueue()
        guard let c = candidate, let pad = c.extendedGamepad else {
            _controllerName = nil
            _onControllerChange?(nil)
            pollBatteryOnQueue(force: true)
            DiagLog.log("no game controller connected", "rp")
            return
        }
        controller = c
        c.handlerQueue = queue
        // Keep the PS / Create / Options buttons for the game instead of the system.
        for button in [pad.buttonHome, pad.buttonOptions, pad.buttonMenu] {
            button?.preferredSystemGestureState = .disabled
        }
        pad.valueChangedHandler = { [weak self] pad, _ in self?.send(pad) }
        if _motionEnabled, let motion = c.motion {
            if motion.sensorsRequireManualActivation { motion.sensorsActive = true }
            motion.valueChangedHandler = { [weak self] _ in
                guard let self, let pad = self.controller?.extendedGamepad else { return }
                self.send(pad)
            }
        }
        rumble = Rumble(controller: c, queue: queue)
        let name = c.vendorName ?? "Controller"
        _controllerName = name
        _onControllerChange?(name)
        pollBatteryOnQueue(force: true)
        DiagLog.log("controller: \(name)\(pad is GCDualSenseGamepad ? " (DualSense)" : "")\(c.motion != nil ? ", motion" : "")\(c.haptics != nil ? ", haptics" : "")", "rp")
        send(pad)
    }

    private func detachOnQueue() {
        if let c = controller {
            c.extendedGamepad?.valueChangedHandler = nil
            c.motion?.valueChangedHandler = nil
            c.motion?.sensorsActive = false
            if let ds = c.extendedGamepad as? GCDualSenseGamepad {
                ds.leftTrigger.setModeOff()
                ds.rightTrigger.setModeOff()
            }
        }
        rumble?.stop()
        rumble = nil
        controller = nil
        touchIDs = [-1, -1]
        resetCombosOnQueue()
        syntheticPSHeld = false
        psPulseToken &+= 1
        syntheticTouch = nil
        swipeToken &+= 1
        pollBatteryOnQueue(force: true)
    }

    private func resetCombosOnQueue() {
        psComboLongTimer?.cancel()
        psComboLongTimer = nil
        psComboStart = nil
        psComboLongFired = false
        psComboSuppressUntilRelease = false
        lastRecentreChord = false
    }

    /// Reads the attached controller's battery and notifies `onBatteryChange` on MainActor if changed.
    func refreshBattery() {
        queue.async { [weak self] in
            self?.pollBatteryOnQueue(force: false)
        }
    }

    private func pollBatteryOnQueue(force: Bool) {
        let percent: Int?
        let isLow: Bool
        if let bat = controller?.battery, bat.batteryLevel >= 0 {
            let p = max(0, min(100, Int((bat.batteryLevel * 100).rounded())))
            percent = p
            isLow = (p <= 15) && (bat.batteryState != .charging && bat.batteryState != .full)
        } else {
            percent = nil
            isLow = false
        }
        if force || !hasReportedBattery || percent != lastBatteryPercent || isLow != lastBatteryLow {
            hasReportedBattery = true
            lastBatteryPercent = percent
            lastBatteryLow = isLow
            let cb = _onBatteryChange
            DispatchQueue.main.async { cb?(percent, isLow) }
        }
    }

    // MARK: - Controller → console

    private func send(_ pad: GCExtendedGamepad) {
        guard let session else { return }
        var s = rp_controller_state()
        var b: UInt32 = 0
        func on(_ pressed: Bool, _ bit: Int) { if pressed { b |= UInt32(bit) } }

        let l3 = pad.leftThumbstickButton?.isPressed ?? false
        let r3 = pad.rightThumbstickButton?.isPressed ?? false
        let createPressed = pad.buttonOptions?.isPressed ?? false
        let optionsPressed = pad.buttonMenu.isPressed
        var suppressCreateOptions = false

        if _combosEnabled {
            let now = ProcessInfo.processInfo.systemUptime
            // Create + Options → PS (short press if released <0.6 s, long press if held ≥0.6 s).
            let psChord = createPressed && optionsPressed
            if psChord {
                suppressCreateOptions = true
                psComboSuppressUntilRelease = true
                if let start = psComboStart {
                    if !psComboLongFired, (now - start) >= 0.6 {
                        psComboLongTimer?.cancel()
                        psComboLongTimer = nil
                        psComboLongFired = true
                        DiagLog.log("combo Create+Options hold → PS long press", "rp")
                        pulsePSOnQueue(long: true, emitNow: false)
                    }
                } else {
                    psComboStart = now
                    psComboLongFired = false
                    let item = DispatchWorkItem { [weak self] in
                        guard let self, self._combosEnabled, self.psComboStart != nil, !self.psComboLongFired else { return }
                        self.psComboLongFired = true
                        self.psComboLongTimer = nil
                        DiagLog.log("combo Create+Options hold → PS long press", "rp")
                        self.pulsePSOnQueue(long: true, emitNow: true)
                    }
                    psComboLongTimer?.cancel()
                    psComboLongTimer = item
                    queue.asyncAfter(deadline: .now() + 0.6, execute: item)
                }
            } else {
                if let start = psComboStart {
                    psComboLongTimer?.cancel()
                    psComboLongTimer = nil
                    psComboStart = nil
                    let elapsed = now - start
                    let alreadyFired = psComboLongFired
                    psComboLongFired = false
                    if !alreadyFired {
                        let isLong = elapsed >= 0.6
                        DiagLog.log("combo Create+Options → PS \(isLong ? "long" : "short") press", "rp")
                        pulsePSOnQueue(long: isLong, emitNow: false)
                    }
                }
                if !createPressed && !optionsPressed {
                    psComboSuppressUntilRelease = false
                }
                suppressCreateOptions = psComboSuppressUntilRelease
            }

            // L3 + R3 → Recentre cinema screen (edge-triggered, 1 s cooldown).
            let recentreChord = l3 && r3
            if recentreChord && !lastRecentreChord, (now - lastRecentreFire) >= 1.0 {
                lastRecentreFire = now
                DiagLog.log("combo L3+R3 → recentre cinema", "rp")
                let cb = _onRecentre
                DispatchQueue.main.async { cb?() }
            }
            lastRecentreChord = recentreChord
        }

        on(pad.buttonA.isPressed, Int(RP_BUTTON_CROSS))
        on(pad.buttonB.isPressed, Int(RP_BUTTON_MOON))
        on(pad.buttonX.isPressed, Int(RP_BUTTON_BOX))
        on(pad.buttonY.isPressed, Int(RP_BUTTON_PYRAMID))
        on(pad.dpad.left.isPressed, Int(RP_BUTTON_DPAD_LEFT))
        on(pad.dpad.right.isPressed, Int(RP_BUTTON_DPAD_RIGHT))
        on(pad.dpad.up.isPressed, Int(RP_BUTTON_DPAD_UP))
        on(pad.dpad.down.isPressed, Int(RP_BUTTON_DPAD_DOWN))
        on(pad.leftShoulder.isPressed, Int(RP_BUTTON_L1))
        on(pad.rightShoulder.isPressed, Int(RP_BUTTON_R1))
        on(l3, Int(RP_BUTTON_L3))
        on(r3, Int(RP_BUTTON_R3))
        if !suppressCreateOptions {
            on(optionsPressed, Int(RP_BUTTON_OPTIONS))
            on(createPressed, Int(RP_BUTTON_SHARE))
        }
        on((pad.buttonHome?.isPressed ?? false) || syntheticPSHeld, Int(RP_BUTTON_PS))
        s.l2 = UInt8(max(0, min(255, (pad.leftTrigger.value * 255).rounded())))
        s.r2 = UInt8(max(0, min(255, (pad.rightTrigger.value * 255).rounded())))
        s.left_x = axis(pad.leftThumbstick.xAxis.value)
        s.left_y = axis(-pad.leftThumbstick.yAxis.value)
        s.right_x = axis(pad.rightThumbstick.xAxis.value)
        s.right_y = axis(-pad.rightThumbstick.yAxis.value)

        s.touches.0 = rp_touch(x: 0, y: 0, id: -1)
        s.touches.1 = rp_touch(x: 0, y: 0, id: -1)
        if let ds = pad as? GCDualSenseGamepad {
            on(ds.touchpadButton.isPressed, Int(RP_BUTTON_TOUCHPAD))
            let primary = touch(0, ds.touchpadPrimary)
            let secondary = touch(1, ds.touchpadSecondary)
            logTouchpad(click: ds.touchpadButton, primary: primary)
            if _touchesEnabled {
                s.touches.0 = primary
                s.touches.1 = secondary
            }
        }
        if let st = syntheticTouch {
            s.touches.0 = st
        }
        s.buttons = b

        s.orient_w = 1
        if _motionEnabled, let m = controller?.motion {
            // GameController: rad/s and g, device frame. chiaki expects the DualSense's own frame,
            // which for a controller held normally matches these axes.
            s.gyro_x = Float(m.rotationRate.x)
            s.gyro_y = Float(m.rotationRate.y)
            s.gyro_z = Float(m.rotationRate.z)
            s.accel_x = Float(m.gravity.x + m.userAcceleration.x)
            s.accel_y = Float(m.gravity.y + m.userAcceleration.y)
            s.accel_z = Float(m.gravity.z + m.userAcceleration.z)
            if m.hasAttitude {
                s.orient_x = Float(m.attitude.x)
                s.orient_y = Float(m.attitude.y)
                s.orient_z = Float(m.attitude.z)
                s.orient_w = Float(m.attitude.w)
            }
        } else {
            s.accel_y = 1   // at rest, gravity along +y as the DualSense reports it lying flat
        }
        session.setController(&s)
    }

    /// Momentary PS-button press (120 ms short, or 1100 ms long for Control Center / power menu).
    /// visionOS keeps the controller's own PS/Home button for its system menu, so the UI and
    /// Create+Options combo need a way to reach the console.
    func pulsePS(long: Bool = false) {
        queue.async { [weak self] in
            self?.pulsePSOnQueue(long: long, emitNow: true)
        }
    }

    private func pulsePSOnQueue(long: Bool, emitNow: Bool) {
        psPulseToken &+= 1
        let token = psPulseToken
        syntheticPSHeld = true
        if emitNow {
            emitCurrentStateOnQueue()
        }
        let duration: TimeInterval = long ? 1.1 : 0.12
        queue.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.psPulseToken == token else { return }
            self.syntheticPSHeld = false
            self.emitCurrentStateOnQueue()
        }
    }

    /// Sends a 5-step synthetic DualSense touchpad swipe (`0...1919 × 0...941`) over ~120 ms
    /// so swipe-dependent games work even when resting-finger touchpad touches are off.
    func swipeTouchpad(direction: TouchpadSwipeDirection) {
        queue.async { [weak self] in
            guard let self, self.session != nil else { return }
            self.swipeToken &+= 1
            let token = self.swipeToken
            let tid = self.nextTouchID
            self.nextTouchID = (self.nextTouchID + 1) & 0x7F
            let points: [(UInt16, UInt16)]
            switch direction {
            case .up:
                points = [(960, 800), (960, 635), (960, 470), (960, 305), (960, 140)]
            case .down:
                points = [(960, 140), (960, 305), (960, 470), (960, 635), (960, 800)]
            case .left:
                points = [(1600, 470), (1280, 470), (960, 470), (640, 470), (320, 470)]
            case .right:
                points = [(320, 470), (640, 470), (960, 470), (1280, 470), (1600, 470)]
            }
            for (i, pt) in points.enumerated() {
                let delay = Double(i) * 0.024
                let step = { [weak self] in
                    guard let self, self.swipeToken == token, self.session != nil else { return }
                    self.syntheticTouch = rp_touch(x: pt.0, y: pt.1, id: tid)
                    self.emitCurrentStateOnQueue()
                }
                if i == 0 {
                    step()
                } else {
                    self.queue.asyncAfter(deadline: .now() + delay, execute: step)
                }
            }
            self.queue.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.swipeToken == token else { return }
                self.syntheticTouch = nil
                self.emitCurrentStateOnQueue()
            }
        }
    }

    private func emitCurrentStateOnQueue() {
        if let pad = controller?.extendedGamepad {
            send(pad)
        } else {
            sendSyntheticOnlyOnQueue()
        }
    }

    private func sendSyntheticOnlyOnQueue() {
        guard let session else { return }
        var s = rp_controller_state()        // zero = neutral sticks (0) and triggers (0)
        s.buttons = syntheticPSHeld ? UInt32(RP_BUTTON_PS) : 0
        s.orient_w = 1
        s.accel_y = 1
        s.touches.0 = syntheticTouch ?? rp_touch(x: 0, y: 0, id: -1)
        s.touches.1 = rp_touch(x: 0, y: 0, id: -1)
        session.setController(&s)
    }

    private func axis(_ v: Float) -> Int16 {
        Int16(max(-32767, min(32767, (v * 32767).rounded())))
    }

    /// Diagnostics for phantom touchpad presses: log each click and each new touch (transitions
    /// only, so a resting thumb doesn't flood the log).
    private var lastTouchpadClick = false
    private var lastTouchID: Int8 = -1
    private func logTouchpad(click: GCControllerButtonInput, primary t: rp_touch) {
        if click.isPressed != lastTouchpadClick {
            lastTouchpadClick = click.isPressed
            DiagLog.log(String(format: "touchpad click %@ (value %.2f) touch id %d at %d,%d",
                               click.isPressed ? "DOWN" : "up", click.value, Int(t.id), Int(t.x), Int(t.y)), "rp")
        }
        if t.id != lastTouchID {
            if t.id >= 0 { DiagLog.log("touchpad touch \(t.id) down at \(t.x),\(t.y)", "rp") }
            else { DiagLog.log("touchpad touch \(lastTouchID) up", "rp") }
            lastTouchID = t.id
        }
    }

    /// DualSense touchpad: GameController gives -1…1 per axis (y up) and 0,0 when untouched.
    private func touch(_ index: Int, _ pad: GCControllerDirectionPad) -> rp_touch {
        let x = pad.xAxis.value, y = pad.yAxis.value
        let down = x != 0 || y != 0
        if !down {
            touchIDs[index] = -1
            return rp_touch(x: 0, y: 0, id: -1)
        }
        if touchIDs[index] < 0 {
            touchIDs[index] = nextTouchID
            nextTouchID = (nextTouchID + 1) & 0x7F
        }
        let px = UInt16(max(0, min(1919, ((x + 1) / 2 * 1919).rounded())))
        let py = UInt16(max(0, min(1079, ((1 - (y + 1) / 2) * 1079).rounded())))
        return rp_touch(x: px, y: py, id: touchIDs[index])
    }

    // MARK: - Console → controller

    func rumble(left: UInt8, right: UInt8) {
        queue.async { [weak self] in
            guard let self else { return }
            let scale = max(0, min(1, self._rumbleStrength))
            guard scale > 0 else { return }
            self.rumble?.set(low: (Float(left) / 255) * scale, high: (Float(right) / 255) * scale)
        }
    }

    /// DualSense adaptive trigger effect (type byte + 10 parameter bytes, as the console sends
    /// them to a real DualSense) translated to the closest GameController mode.
    func triggerEffects(leftType: UInt8, left: [UInt8], rightType: UInt8, right: [UInt8]) {
        queue.async { [weak self] in
            guard let self,
                  let ds = self.controller?.extendedGamepad as? GCDualSenseGamepad else { return }
            let scale = max(0, min(1, self._triggerStrength))
            guard self._triggerEffectsEnabled, scale > 0 else {
                ds.leftTrigger.setModeOff()
                ds.rightTrigger.setModeOff()
                return
            }
            Self.apply(type: leftType, params: left, scale: scale, to: ds.leftTrigger)
            Self.apply(type: rightType, params: right, scale: scale, to: ds.rightTrigger)
        }
    }

    private static func apply(type: UInt8, params p: [UInt8], scale: Float, to trigger: GCDualSenseAdaptiveTrigger) {
        guard p.count >= 10, scale > 0 else { trigger.setModeOff(); return }
        func zones(_ lo: UInt8, _ hi: UInt8) -> [Int] {
            let mask = Int(lo) | (Int(hi) << 8)
            return (0..<10).filter { mask & (1 << $0) != 0 }
        }
        switch type {
        case 0x21:   // feedback: zone mask + 3-bit strength per zone
            let active = zones(p[0], p[1])
            guard let first = active.first else { trigger.setModeOff(); return }
            let packed = UInt32(p[2]) | (UInt32(p[3]) << 8) | (UInt32(p[4]) << 16) | (UInt32(p[5]) << 24)
            let strength = active.map { Int((packed >> (3 * UInt32($0))) & 0x7) }.max() ?? 0
            trigger.setModeFeedbackWithStartPosition(Float(first) / 9,
                                                     resistiveStrength: (Float(strength + 1) / 8) * scale)
        case 0x25:   // weapon: start and end zone bits + strength
            let active = zones(p[0], p[1])
            guard let start = active.first, let end = active.last, end > start else { trigger.setModeOff(); return }
            trigger.setModeWeaponWithStartPosition(Float(start) / 9, endPosition: Float(end) / 9,
                                                   resistiveStrength: (Float(min(7, Int(p[2])) + 1) / 8) * scale)
        case 0x26:   // vibration: zone mask + amplitude per zone + frequency (Hz)
            let active = zones(p[0], p[1])
            guard let first = active.first else { trigger.setModeOff(); return }
            let packed = UInt32(p[2]) | (UInt32(p[3]) << 8) | (UInt32(p[4]) << 16) | (UInt32(p[5]) << 24)
            let amp = active.map { Int((packed >> (3 * UInt32($0))) & 0x7) }.max() ?? 0
            trigger.setModeVibrationWithStartPosition(Float(first) / 9,
                                                      amplitude: (Float(amp + 1) / 8) * scale,
                                                      frequency: Float(p[8]) / 255)
        default:     // 0x05 off, and the legacy simple modes
            trigger.setModeOff()
        }
    }

    /// Two continuous haptic players (left handle = low-frequency motor, right = high) whose
    /// intensity follows the console's rumble values. All mutations run on `queue`.
    private final class Rumble: @unchecked Sendable {
        private let queue: DispatchQueue
        private var leftEngine: CHHapticEngine?
        private var rightEngine: CHHapticEngine?
        private var leftPlayer: CHHapticAdvancedPatternPlayer?
        private var rightPlayer: CHHapticAdvancedPatternPlayer?
        private var stopped = false

        init?(controller: GCController, queue: DispatchQueue) {
            guard let haptics = controller.haptics else { return nil }
            self.queue = queue
            setupHandle(haptics: haptics, locality: .leftHandle, sharpness: 0.2, isLeft: true)
            setupHandle(haptics: haptics, locality: .rightHandle, sharpness: 0.8, isLeft: false)
            if leftPlayer == nil && rightPlayer == nil { return nil }
        }

        private func setupHandle(haptics: GCDeviceHaptics, locality: GCHapticsLocality, sharpness: Float, isLeft: Bool) {
            guard let engine = haptics.createEngine(withLocality: locality) else { return }
            engine.resetHandler = { [weak self] in
                self?.queue.async { [weak self] in
                    self?.restartHandle(isLeft: isLeft, sharpness: sharpness)
                }
            }
            if isLeft { leftEngine = engine } else { rightEngine = engine }
            startEngine(engine, isLeft: isLeft, sharpness: sharpness, label: locality.rawValue)
        }

        private func restartHandle(isLeft: Bool, sharpness: Float) {
            guard !stopped, let engine = isLeft ? leftEngine : rightEngine else { return }
            startEngine(engine, isLeft: isLeft, sharpness: sharpness, label: isLeft ? "leftHandle" : "rightHandle")
        }

        private func startEngine(_ engine: CHHapticEngine, isLeft: Bool, sharpness: Float, label: String) {
            do {
                try engine.start()
                let event = CHHapticEvent(eventType: .hapticContinuous, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                ], relativeTime: 0, duration: 3600)
                let pattern = try CHHapticPattern(events: [event], parameters: [])
                let player = try engine.makeAdvancedPlayer(with: pattern)
                player.loopEnabled = true
                try player.sendParameters([CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: 0, relativeTime: 0)], atTime: CHHapticTimeImmediate)
                try player.start(atTime: CHHapticTimeImmediate)
                if isLeft { leftPlayer = player } else { rightPlayer = player }
            } catch {
                if isLeft { leftPlayer = nil } else { rightPlayer = nil }
                DiagLog.log("rumble unavailable on \(label): \(error.localizedDescription)", "rp")
            }
        }

        func set(low: Float, high: Float) {
            if let leftPlayer {
                try? leftPlayer.sendParameters(
                    [CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: low, relativeTime: 0)],
                    atTime: CHHapticTimeImmediate)
            }
            if let rightPlayer {
                try? rightPlayer.sendParameters(
                    [CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: high, relativeTime: 0)],
                    atTime: CHHapticTimeImmediate)
            }
        }

        func stop() {
            stopped = true
            leftEngine?.resetHandler = {}
            rightEngine?.resetHandler = {}
            try? leftPlayer?.stop(atTime: CHHapticTimeImmediate)
            try? rightPlayer?.stop(atTime: CHHapticTimeImmediate)
            leftEngine?.stop()
            rightEngine?.stop()
            leftPlayer = nil
            rightPlayer = nil
            leftEngine = nil
            rightEngine = nil
        }
    }
}
