import SwiftUI

/// Interactive subwoofer test-tone and click+thump sync calibration wizard.
struct BassCalibrationView: View {
    @EnvironmentObject private var bassLink: BassLink
    @ObservedObject private var routeProfiles = BassRouteProfiles.shared
    @StateObject private var calibrator = BassCalibrator()

    var body: some View {
        Form {
            connectionAndLevelSection
            syncCalibrationSection
        }
        #if !os(tvOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("Subwoofer calibration")
        .onChange(of: routeProfiles.currentLeadMs) { _, newLead in
            calibrator.updateLeadMs(newLead)
        }
        .onDisappear {
            calibrator.stop()
        }
    }

    // MARK: - Section 1: Connection & Level Check

    private var connectionAndLevelSection: some View {
        Section {
            StatusRow(
                connected: bassLink.state == .connected,
                text: bassLink.state == .connected ? (bassLink.peripheralName ?? "Receiver") : bassLink.state.rawValue.capitalized
            )
            if bassLink.state == .off {
                Button("Connect subwoofer") { bassLink.start() }
            }

            if bassLink.levelDb >= 8 {
                Label(
                    "High software boost (+\(Int(bassLink.levelDb)) dB) — turn up the subwoofer's own gain knob to avoid limiting.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.footnote)
                .foregroundStyle(.orange)
            }

            Picker("Sub level", selection: $bassLink.levelDb) {
                ForEach(BassLink.levelSteps, id: \.self) { db in
                    Text(BassLink.levelLabel(db)).tag(db)
                }
            }

            Toggle("Mute sub", isOn: $bassLink.muted)

            toneGainRow

            BassMiniVUMeter(levelDb: calibrator.liveLevelDb, isActive: calibrator.mode != .idle)

            HStack(spacing: 12) {
                toneButton(title: "50 Hz Tone", hz: 50)
                toneButton(title: "80 Hz Tone", hz: 80)
                Spacer()
                Button("Stop", role: .destructive) {
                    calibrator.stop()
                }
                .buttonStyle(.bordered)
                .disabled(calibrator.mode == .idle)
            }
        } header: {
            Label("Connection & Level Check", systemImage: "waveform")
        }
    }

    @ViewBuilder
    private var toneGainRow: some View {
        #if os(tvOS)
        HStack {
            Text("Test tone output: \(Int((calibrator.toneGain * 100).rounded()))%")
            Spacer()
            Button("−") {
                calibrator.toneGain = max(BassCalibrator.toneGainRange.lowerBound, (calibrator.toneGain - 0.05).roundedToStep(0.05))
            }
            .buttonStyle(.bordered)
            Button("+") {
                calibrator.toneGain = min(BassCalibrator.toneGainRange.upperBound, (calibrator.toneGain + 0.05).roundedToStep(0.05))
            }
            .buttonStyle(.bordered)
        }
        #else
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Test tone output")
                Spacer()
                Text("\(Int((calibrator.toneGain * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $calibrator.toneGain, in: BassCalibrator.toneGainRange, step: 0.05)
        }
        #endif
    }

    @ViewBuilder
    private func toneButton(title: String, hz: Double) -> some View {
        let isActive = calibrator.mode == .testTone(hz: hz)
        if isActive {
            Button(title) {
                calibrator.stop()
            }
            .buttonStyle(.borderedProminent)
        } else {
            Button(title) {
                calibrator.startTone(hz: hz, bassLink: bassLink)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - Section 2: Sync Calibration (Click + Thump)

    private var syncCalibrationSection: some View {
        Section {
            Text("Tap Start Sync, then adjust Bass lead until the headset click and sub thump land as one impact.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if calibrator.mode == .syncPulse {
                Button(role: .destructive) {
                    calibrator.stop()
                } label: {
                    Label("Stop Sync", systemImage: "stop.fill")
                }
            } else {
                Button {
                    calibrator.startSync(leadMs: routeProfiles.currentLeadMs, bassLink: bassLink)
                } label: {
                    Label("Start Sync", systemImage: "metronome.fill")
                }
            }

            LabeledContent("Audio route", value: routeProfiles.currentRouteName)

            HStack {
                Text("Bass lead: \(routeProfiles.currentLeadMs) ms")
                    .monospacedDigit()
                Spacer()
                Button("−10 ms") {
                    adjustLead(by: -10)
                }
                .buttonStyle(.bordered)
                .disabled(routeProfiles.currentLeadMs <= BassRouteProfiles.leadRange.lowerBound)
                Button("+10 ms") {
                    adjustLead(by: 10)
                }
                .buttonStyle(.bordered)
                .disabled(routeProfiles.currentLeadMs >= BassRouteProfiles.leadRange.upperBound)
            }

            HStack {
                Text("Receiver delay: \(bassLink.extraDelayMs) ms")
                    .monospacedDigit()
                Spacer()
                Button("−10 ms") {
                    bassLink.extraDelayMs = max(0, bassLink.extraDelayMs - 10)
                }
                .buttonStyle(.bordered)
                .disabled(bassLink.extraDelayMs <= 0)
                Button("+10 ms") {
                    bassLink.extraDelayMs = min(400, bassLink.extraDelayMs + 10)
                }
                .buttonStyle(.bordered)
                .disabled(bassLink.extraDelayMs >= 400)
            }

            Button {
                adjustLead(by: 10)
            } label: {
                Label("Thump feels late (+10 ms lead)", systemImage: "forward.fill")
            }

            Button {
                if routeProfiles.currentLeadMs > 0 {
                    adjustLead(by: -10)
                } else {
                    bassLink.extraDelayMs = min(400, bassLink.extraDelayMs + 10)
                }
            } label: {
                Label("Thump feels early (−10 ms lead)", systemImage: "backward.fill")
            }

            if routeProfiles.currentLeadMs == 0 {
                Text("At 0 ms Bass lead, tapping \"Thump feels early\" adds +10 ms to Receiver delay instead.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Label("Sync Calibration (Click + Thump)", systemImage: "timer")
        }
    }

    private func adjustLead(by delta: Int) {
        let next = routeProfiles.currentLeadMs + delta
        routeProfiles.setLeadMs(next)
        calibrator.updateLeadMs(routeProfiles.currentLeadMs)
    }
}

/// Compact horizontal VU bar driven by `BassCalibrator.liveLevelDb` (-60…0 dB).
private struct BassMiniVUMeter: View {
    let levelDb: Float
    let isActive: Bool

    private var normalized: CGFloat {
        guard isActive else { return 0 }
        let clamped = max(-60, min(0, levelDb))
        return CGFloat((clamped + 60) / 60)
    }

    private var barColor: Color {
        if levelDb >= -3 { return .orange }
        if levelDb >= -12 { return .yellow }
        return .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Sub output level")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(isActive ? String(format: "%.0f dB", levelDb) : "Idle")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(0, geo.size.width * normalized))
                }
            }
            .frame(height: 10)
        }
        .padding(.vertical, 2)
    }
}

private extension Double {
    func roundedToStep(_ step: Double) -> Double {
        (self / step).rounded() * step
    }
}
