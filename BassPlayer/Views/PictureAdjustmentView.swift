import SwiftUI

/// Settings → Picture adjustment: brightness, contrast, saturation, gamma and sharpness for
/// everything the app shows (films and Remote Play, window and cinema).
struct PictureAdjustmentView: View {
    var body: some View {
        Form {
            Section {
                PictureAdjustmentControls()
            } footer: {
                Text("Applies to films and PlayStation Remote Play, in the window and in the cinema. Gamma above 1 darkens the mid-tones, below 1 lifts them. Changes show straight away.")
            }
        }
        #if !os(tvOS)
        .formStyle(.grouped)
        #endif
        .navigationTitle("Picture adjustment")
    }
}

/// The sliders themselves, for the Settings page, the Remote Play strip, the cinema panel and
/// the cinema's screen settings.
struct PictureAdjustmentControls: View {
    @ObservedObject private var adjust = PictureAdjustments.shared
    typealias V = PictureAdjustments.Values

    var body: some View {
        PictureSliderRow("Brightness", systemImage: "sun.max", value: $adjust.values.brightness,
                         range: V.brightnessRange, neutral: 0, step: 0.01, format: "%+.2f")
        PictureSliderRow("Contrast", systemImage: "circle.lefthalf.filled", value: $adjust.values.contrast,
                         range: V.contrastRange, neutral: 1, step: 0.05, format: "%.2f")
        PictureSliderRow("Saturation", systemImage: "drop.halffull", value: $adjust.values.saturation,
                         range: V.saturationRange, neutral: 1, step: 0.05, format: "%.2f")
        PictureSliderRow("Gamma", systemImage: "chart.line.uptrend.xyaxis", value: $adjust.values.gamma,
                         range: V.gammaRange, neutral: 1, step: 0.05, format: "%.2f")
        PictureSliderRow("Sharpness", systemImage: "triangle.lefthalf.filled", value: $adjust.values.sharpness,
                         range: V.sharpnessRange, neutral: 0, step: 0.1, format: "%.1f")
        Button("Reset picture") { adjust.reset() }
            .disabled(adjust.values.isNeutral)
    }
}

/// One control: a slider (visionOS) or − / + buttons (tvOS has no Slider), with the value and a
/// double-tap-to-reset on the label.
struct PictureSliderRow: View {
    let title: String
    let systemImage: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let neutral: Double
    let step: Double
    let format: String

    init(_ title: String, systemImage: String, value: Binding<Double>, range: ClosedRange<Double>,
         neutral: Double, step: Double, format: String) {
        self.title = title; self.systemImage = systemImage; _value = value
        self.range = range; self.neutral = neutral; self.step = step; self.format = format
    }

    var body: some View {
        #if os(tvOS)
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Text(String(format: format, value)).monospacedDigit().foregroundStyle(.secondary)
            Button("−") { value = max(range.lowerBound, (value - step).rounded(to: step)) }
                .buttonStyle(.bordered)
            Button("+") { value = min(range.upperBound, (value + step).rounded(to: step)) }
                .buttonStyle(.bordered)
        }
        #else
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                Text(String(format: format, value)).monospacedDigit().foregroundStyle(.secondary)
                if abs(value - neutral) > 0.0001 {
                    Button { value = neutral } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.borderless)
                        .help("Reset \(title.lowercased())")
                }
            }
            Slider(value: $value, in: range, step: step)
        }
        #endif
    }
}

private extension Double {
    /// Snap to the step grid so − / + land on round values.
    func rounded(to step: Double) -> Double { (self / step).rounded() * step }
}

/// The controls with a title, for popovers, sheets and the cinema panel.
struct PictureAdjustmentPanel: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Picture adjustment", systemImage: "slider.horizontal.3").font(.headline)
            PictureAdjustmentControls()
        }
    }
}
