import Foundation
import Combine
import GameController

/// Routes game-controller buttons to media playback controls when Remote Play is idle.
/// Never attaches (and immediately detaches) whenever Remote Play is waking, connecting or streaming.
@MainActor
final class MediaControlInput {
    static let shared = MediaControlInput()

    struct Handlers {
        var onTogglePlayPause: () -> Void = {}
        var onSkip: (Int) -> Void = { _ in }
        var onToggleHUD: () -> Void = {}
        var onRecentre: () -> Void = {}
    }

    private var activeOwner: String?
    private var handlers = Handlers()
    private var observers: [NSObjectProtocol] = []
    private var rpCancellable: AnyCancellable?
    private weak var attachedController: GCController?

    // Edge-trigger bookkeeping so actions fire once on press down.
    private struct ButtonSnapshot {
        var a = false
        var l1 = false
        var r1 = false
        var up = false
        var down = false
        var menu = false
        var options = false
        var touchpad = false
    }
    private var previous = ButtonSnapshot()

    private init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidBecomeCurrent, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        })
        rpCancellable = RemotePlayController.shared.$state.sink { [weak self] _ in
            Task { @MainActor in self?.reconcile() }
        }
    }

    func activate(owner: String, handlers: Handlers) {
        activeOwner = owner
        self.handlers = handlers
        reconcile()
    }

    func deactivate(owner: String) {
        guard activeOwner == owner else { return }
        activeOwner = nil
        handlers = Handlers()
        detach()
    }

    private func reconcile() {
        guard activeOwner != nil, RemotePlayController.shared.state == .idle else {
            detach()
            return
        }
        let candidate = GCController.current?.extendedGamepad != nil
            ? GCController.current
            : GCController.controllers().first { $0.extendedGamepad != nil }
        guard let c = candidate, let pad = c.extendedGamepad else {
            detach()
            return
        }
        if attachedController === c { return }
        detach()
        attachedController = c
        c.handlerQueue = .main
        previous = snapshot(of: pad)
        pad.valueChangedHandler = { [weak self] pad, _ in
            MainActor.assumeIsolated {
                self?.handle(pad)
            }
        }
    }

    private func detach() {
        if let c = attachedController {
            // Only clear if Remote Play isn't currently owning the controller.
            if RemotePlayController.shared.state == .idle {
                c.extendedGamepad?.valueChangedHandler = nil
            }
            attachedController = nil
        }
        previous = ButtonSnapshot()
    }

    private func snapshot(of pad: GCExtendedGamepad) -> ButtonSnapshot {
        let touchpad = (pad as? GCDualSenseGamepad)?.touchpadButton.isPressed ?? false
        return ButtonSnapshot(
            a: pad.buttonA.isPressed,
            l1: pad.leftShoulder.isPressed,
            r1: pad.rightShoulder.isPressed,
            up: pad.dpad.up.isPressed,
            down: pad.dpad.down.isPressed,
            menu: pad.buttonMenu.isPressed,
            options: pad.buttonOptions?.isPressed ?? false,
            touchpad: touchpad
        )
    }

    private func handle(_ pad: GCExtendedGamepad) {
        guard activeOwner != nil, RemotePlayController.shared.state == .idle else {
            detach()
            return
        }
        let cur = snapshot(of: pad)
        let prev = previous
        previous = cur

        if cur.a && !prev.a {
            handlers.onTogglePlayPause()
        }
        if cur.l1 && !prev.l1 {
            handlers.onSkip(-10)
        }
        if cur.r1 && !prev.r1 {
            handlers.onSkip(30)
        }
        if cur.up && !prev.up {
            adjustBass(by: 1)
        }
        if cur.down && !prev.down {
            adjustBass(by: -1)
        }
        if cur.menu && !prev.menu {
            handlers.onToggleHUD()
        }
        if (cur.options && !prev.options) || (cur.touchpad && !prev.touchpad) {
            handlers.onRecentre()
        }
    }

    private func adjustBass(by delta: Double) {
        guard let link = BassLinkHolder.shared else { return }
        link.levelDb = max(-12, min(12, link.levelDb + delta))
    }
}
