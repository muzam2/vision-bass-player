import SwiftUI
import AVFoundation
import GameController
#if canImport(UIKit)
import UIKit
#endif

/// The stream: the console's picture in a window (visionOS) or full screen (tvOS), with a
/// small control strip. Closing the window ends the session, except when the picture moves to
/// the cinema screen.
struct RemotePlayStreamView: View {
    @ObservedObject private var rp = RemotePlayController.shared
    @State private var loginPin = ""
    @State private var showPicture = false
    @State private var confirmDisconnect = false
    @State private var lowBatteryDismissed = false
    #if os(visionOS)
    @EnvironmentObject private var immersive: ImmersiveScreenModel
    @Environment(\.openImmersiveSpace) private var openSpace
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var scene: UIWindowScene?
    #else
    @Environment(\.dismiss) private var dismiss
    #endif
    #if os(tvOS)
    @State private var showControls = false
    #endif

    var body: some View {
        ZStack {
            Color.black
            RemotePlayLayerView(sink: rp.frameSink)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            overlay
            if rp.showStats { statsOverlay }
        }
        .ignoresSafeArea()
        .onChange(of: rp.controllerLowBattery) { _, isLow in
            if !isLow { lowBatteryDismissed = false }
        }
        #if os(visionOS)
        .handlesGameControllerEvents(matching: .gamepad)
        .ornament(attachmentAnchor: .scene(.bottom)) { controls.padding(12).glassBackgroundEffect() }
        .background(WindowSceneProbe { s in
            if let s, scene !== s {
                scene = s
                rp.registerStreamScene(s.session.persistentIdentifier)
            }
        })
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)) { n in
            guard let scene, (n.object as? UIWindowScene) === scene else { return }
            rp.unregisterStreamScene(scene.session.persistentIdentifier)
        }
        #elseif os(tvOS)
        .overlay(alignment: .bottom) {
            if showControls {
                controls
                    .padding(16)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 40)
            }
        }
        .onPlayPauseCommand { showControls.toggle() }
        .onExitCommand {
            if showControls {
                showControls = false
            } else if rp.state == .streaming {
                confirmDisconnect = true
            } else {
                rp.disconnect()
                dismiss()
            }
        }
        .onDisappear {
            if rp.state.isActive { rp.disconnect() }
        }
        .sheet(isPresented: $showPicture) {
            NavigationStack {
                PictureAdjustmentView()
            }
        }
        #else
        .overlay(alignment: .bottom) { controls.padding(.bottom, 40) }
        .sheet(isPresented: $showPicture) {
            NavigationStack {
                PictureAdjustmentView()
            }
        }
        #endif
        .alert("Console passcode", isPresented: Binding(get: { rp.loginPinRequest != nil }, set: { if !$0 { rp.loginPinRequest = nil } })) {
            SecureField("Passcode", text: $loginPin)
            Button("Send") { rp.submitLoginPin(loginPin); loginPin = "" }
            Button("Cancel", role: .cancel) { rp.disconnect() }
        } message: {
            Text(rp.loginPinRequest?.incorrect == true ? "That passcode was wrong. Try again." : "The user on the console has a login passcode.")
        }
        .confirmationDialog("End Remote Play?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                rp.disconnect()
                close()
            }
            Button("Put PS5 in Rest Mode & Disconnect") {
                Task {
                    await rp.disconnectAndSleep()
                    close()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var overlay: some View {
        switch rp.state {
        case .waking, .connecting:
            VStack(spacing: 16) {
                ProgressView().controlSize(.large)
                Text(rp.state == .waking ? "Waking \(rp.activeConsole?.displayName ?? "the console")…" : "Connecting…")
                    .font(.title3)
            }
        case .failed(let text):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text(text).multilineTextAlignment(.center).frame(maxWidth: 600)
                HStack {
                    if let c = rp.activeConsole {
                        Button("Try again") { rp.connect(c) }
                    }
                    Button("Close") { close() }
                }
            }
            .padding(32)
        case .idle:
            VStack(spacing: 12) {
                Text("Not connected").font(.title3)
                Button("Close") { close() }
            }
        case .streaming:
            if rp.controllerName == nil {
                VStack {
                    Label("Connect a controller in Settings › Bluetooth", systemImage: "gamecontroller")
                        .padding(12)
                        .background(.black.opacity(0.6), in: Capsule())
                    Spacer()
                }
                .padding(.top, 24)
            } else if rp.controllerLowBattery, !lowBatteryDismissed {
                VStack {
                    HStack(spacing: 10) {
                        Image(systemName: "battery.25")
                            .foregroundStyle(.orange)
                        Text("Controller battery low\(rp.controllerBatteryPercent.map { " (\($0)%)" } ?? "")")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                        Button {
                            lowBatteryDismissed = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss low battery warning")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.72), in: Capsule())
                    Spacer()
                }
                .padding(.top, 24)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            #if os(visionOS)
            Button {
                Task {
                    rp.cinemaShowing = true
                    rp.frameSink.setCinema(true)
                    let result = await openSpace(id: ImmersiveScreenSpace.id)
                    if case .opened = result {
                        dismissWindow(id: RemotePlayWindow.id)
                    } else {
                        rp.cinemaShowing = false
                        rp.frameSink.setCinema(false)
                    }
                    DiagLog.log("remote play cinema → \(result)", "rp")
                }
            } label: { Label("Cinema", systemImage: "rectangle.inset.filled.on.rectangle") }
                .disabled(rp.state != .streaming || immersive.isOpen)
            #endif
            Menu {
                Button { rp.pressPS(long: false) } label: {
                    Label("PS button (short)", systemImage: "house.fill")
                }
                Button { rp.pressPS(long: true) } label: {
                    Label("PS button (hold — Power/Control Center)", systemImage: "power.circle")
                }
            } label: {
                Label("PS", systemImage: "house.fill")
            } primaryAction: {
                rp.pressPS(long: false)
            }
            .disabled(rp.state != .streaming)
            Menu {
                ForEach(TouchpadSwipeDirection.allCases) { dir in
                    Button { rp.swipeTouchpad(dir) } label: {
                        Label(dir.label, systemImage: dir.systemImage)
                    }
                }
            } label: {
                Label("Swipe", systemImage: "hand.draw")
            }
            .disabled(rp.state != .streaming)
            Button { showPicture.toggle() } label: { Label("Picture", systemImage: "slider.horizontal.3") }
                #if os(visionOS)
                .popover(isPresented: $showPicture) { PictureAdjustmentPanel().frame(width: 440).padding(24) }
                #endif
            BassLevelMenu()
            Button { rp.showStats.toggle() } label: { Label("Stats", systemImage: "chart.bar") }
            if let pct = rp.controllerBatteryPercent {
                Label("\(pct)%", systemImage: batterySymbol(for: pct))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(rp.controllerLowBattery ? .orange : .secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            Button(role: .destructive) { confirmDisconnect = true } label: { Label("Disconnect", systemImage: "xmark.circle") }
        }
        .labelStyle(.titleAndIcon)
    }

    private func batterySymbol(for percent: Int) -> String {
        if rp.controllerLowBattery || percent <= 35 { return "battery.25" }
        if percent <= 60 { return "battery.50" }
        if percent <= 85 { return "battery.75" }
        return "battery.100"
    }

    private var statsOverlay: some View {
        VStack {
            HStack {
                RemotePlayStatsLabel(stats: rp.stats)
                    .padding(10)
                    .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                Spacer()
            }
            Spacer()
        }
        .padding(20)
    }

    private func close() {
        #if os(visionOS)
        dismissWindow(id: RemotePlayWindow.id)
        #else
        dismiss()
        #endif
    }
}

/// Only this redraws once a second.
private struct RemotePlayStatsLabel: View {
    @ObservedObject var stats: RemotePlayStats
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(stats.size) · \(stats.fps) fps")
            Text("lost \(stats.lost) · decode errors \(stats.failed)")
            Text("audio \(stats.audioMs) ms · underruns \(stats.underruns)")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white)
    }
}

/// UIView backed by an `AVSampleBufferDisplayLayer` that the frame sink enqueues into.
struct RemotePlayLayerView: UIViewRepresentable {
    let sink: RemotePlayFrameSink

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.backgroundColor = .black
        v.displayLayer.videoGravity = .resizeAspect
        sink.attach(v.displayLayer)
        return v
    }

    func updateUIView(_ uiView: LayerView, context: Context) {
        sink.attach(uiView.displayLayer)
    }

    static func dismantleUIView(_ uiView: LayerView, coordinator: ()) {
        RemotePlayController.shared.frameSink.detach(uiView.displayLayer)
    }
}
