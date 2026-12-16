import SwiftUI
import KSPlayer

/// The user's subtitle size, in percent of the default. Stored once, read everywhere.
enum SubtitleSize {
    static let key = "subtitle.sizePercent"
    static let options = [60, 80, 100, 125, 150, 200]
}

/// Persisted subtitle styling shared across visionOS (window + cinema) and tvOS.
@MainActor
final class SubtitleAppearance: ObservableObject {
    static let shared = SubtitleAppearance()

    enum TextColor: String, CaseIterable, Identifiable {
        case white
        case yellow

        var id: String { rawValue }

        var label: String {
            switch self {
            case .white: return "White"
            case .yellow: return "Yellow"
            }
        }

        var color: Color {
            switch self {
            case .white: return .white
            case .yellow: return Color(red: 1.0, green: 0.92, blue: 0.35)
            }
        }
    }

    private let d = UserDefaults.standard

    @Published var textColor: TextColor {
        didSet { d.set(textColor.rawValue, forKey: "sub.textColor") }
    }
    /// Background pill opacity (0…0.85).
    @Published var backgroundOpacity: Double {
        didSet { d.set(backgroundOpacity, forKey: "sub.bgOpacity") }
    }
    @Published var dropShadow: Bool {
        didSet { d.set(dropShadow, forKey: "sub.dropShadow") }
    }
    /// Vertical lift in points (-120…160; positive lifts subtitles higher).
    @Published var verticalOffset: Double {
        didSet { d.set(verticalOffset, forKey: "sub.verticalOffset") }
    }
    /// 3D cinema depth Z-offset in metres (-0.25…0.25; positive moves subtitles closer to viewer).
    @Published var stereoDepthZ: Double {
        didSet { d.set(stereoDepthZ, forKey: "sub.stereoDepthZ") }
    }

    private init() {
        let d = UserDefaults.standard
        textColor = TextColor(rawValue: d.string(forKey: "sub.textColor") ?? "") ?? .white
        backgroundOpacity = d.object(forKey: "sub.bgOpacity") == nil ? 0.35 : min(0.85, max(0, d.double(forKey: "sub.bgOpacity")))
        dropShadow = d.object(forKey: "sub.dropShadow") == nil ? true : d.bool(forKey: "sub.dropShadow")
        verticalOffset = d.object(forKey: "sub.verticalOffset") == nil ? 0 : min(160, max(-120, d.double(forKey: "sub.verticalOffset")))
        stereoDepthZ = d.object(forKey: "sub.stereoDepthZ") == nil ? 0.03 : min(0.25, max(-0.25, d.double(forKey: "sub.stereoDepthZ")))
    }

    var isDefault: Bool {
        textColor == .white && abs(backgroundOpacity - 0.35) < 0.001 && dropShadow
            && abs(verticalOffset) < 0.5 && abs(stereoDepthZ - 0.03) < 0.001
    }

    func reset() {
        textColor = .white
        backgroundOpacity = 0.35
        dropShadow = true
        verticalOffset = 0
        stereoDepthZ = 0.03
    }
}

/// Draws the current subtitle cue(s). `base` is the point size at 100 %; the user's
/// subtitle size and `SubtitleAppearance` settings style it on both visionOS and tvOS.
struct SubtitleOverlay: View {
    @ObservedObject var model: SubtitleModel
    var base: CGFloat = 26
    /// Set `false` when the host positions subtitles in 3D space (cinema attachment).
    var applyVerticalOffset: Bool = true
    @AppStorage(SubtitleSize.key) private var scalePercent: Int = 100
    @ObservedObject private var appearance = SubtitleAppearance.shared

    private var fontSize: CGFloat { base * CGFloat(scalePercent) / 100 }

    var body: some View {
        VStack(spacing: 6) {
            Spacer(minLength: 0)
            ForEach(model.parts) { part in
                if let image = part.image {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: fontSize * 5)
                } else if let text = part.text {
                    // Plain string: the parsed cue carries its own font attributes (KSPlayer's
                    // textFontSize / ASS styles), which would override the size chosen here.
                    Text(text.string)
                        .font(.system(size: fontSize, weight: .medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(appearance.textColor.color)
                        .shadow(color: appearance.dropShadow ? .black.opacity(0.9) : .clear, radius: 3, x: 0, y: 1)
                        .shadow(color: appearance.dropShadow ? .black.opacity(0.9) : .clear, radius: 1, x: 0, y: 0)
                        .padding(.horizontal, 12).padding(.vertical, 4)
                        .background(
                            appearance.backgroundOpacity > 0.005
                                ? Color.black.opacity(appearance.backgroundOpacity)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                }
            }
        }
        .padding(.horizontal, 60)
        .offset(y: applyVerticalOffset ? -CGFloat(appearance.verticalOffset) : 0)
        .allowsHitTesting(false)
    }
}

/// Controls for subtitle size, colour, background opacity, drop shadow, position, and 3D depth.
struct SubtitleStyleControls: View {
    var showStereoDepth: Bool = false
    var onInteract: () -> Void = {}
    @AppStorage(SubtitleSize.key) private var scalePercent: Int = 100
    @ObservedObject private var appearance = SubtitleAppearance.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Size")
                Spacer()
                Picker("Subtitle size", selection: $scalePercent) {
                    ForEach(SubtitleSize.options, id: \.self) { p in
                        Text(p == 100 ? "Normal" : "\(p)%").tag(p)
                    }
                }
                .labelsHidden()
            }

            HStack {
                Text("Text colour")
                Spacer()
                Picker("Text colour", selection: $appearance.textColor) {
                    ForEach(SubtitleAppearance.TextColor.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 200)
            }

            Toggle("Drop shadow", isOn: $appearance.dropShadow)

            #if os(tvOS)
            tvStepRow("Background", value: String(format: "%.0f%%", appearance.backgroundOpacity * 100),
                      minus: { appearance.backgroundOpacity = max(0, ((appearance.backgroundOpacity - 0.1) * 10).rounded() / 10) },
                      plus: { appearance.backgroundOpacity = min(0.85, ((appearance.backgroundOpacity + 0.1) * 10).rounded() / 10) })
            tvStepRow("Vertical position", value: String(format: "%+.0f pt", appearance.verticalOffset),
                      minus: { appearance.verticalOffset = max(-120, appearance.verticalOffset - 15) },
                      plus: { appearance.verticalOffset = min(160, appearance.verticalOffset + 15) })
            #else
            sliderRow("Background", value: $appearance.backgroundOpacity, range: 0...0.85, step: 0.05,
                      formatted: String(format: "%.0f%%", appearance.backgroundOpacity * 100))
            sliderRow("Vertical position", value: $appearance.verticalOffset, range: -120...160, step: 5,
                      formatted: String(format: "%+.0f pt", appearance.verticalOffset))
            if showStereoDepth {
                sliderRow("3D depth offset", value: $appearance.stereoDepthZ, range: -0.25...0.25, step: 0.01,
                          formatted: String(format: "%+.2f m", appearance.stereoDepthZ))
            }
            #endif

            Button("Reset style") {
                onInteract()
                scalePercent = 100
                appearance.reset()
            }
            .disabled(scalePercent == 100 && appearance.isDefault)
        }
        .onChange(of: scalePercent) { _, _ in onInteract() }
        .onChange(of: appearance.textColor) { _, _ in onInteract() }
        .onChange(of: appearance.backgroundOpacity) { _, _ in onInteract() }
        .onChange(of: appearance.dropShadow) { _, _ in onInteract() }
        .onChange(of: appearance.verticalOffset) { _, _ in onInteract() }
        .onChange(of: appearance.stereoDepthZ) { _, _ in onInteract() }
    }

    #if os(tvOS)
    private func tvStepRow(_ label: String, value: String, minus: @escaping () -> Void, plus: @escaping () -> Void) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(.secondary)
            Button("−") { onInteract(); minus() }.buttonStyle(.bordered)
            Button("+") { onInteract(); plus() }.buttonStyle(.bordered)
        }
    }
    #else
    private func sliderRow(_ label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double, formatted: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(formatted).monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }
    #endif
}

#if os(visionOS)
/// "Aa" button: opens a full subtitle appearance popover (size, colour, background, shadow, position, 3D depth).
struct SubtitleStyleMenu: View {
    var showStereoDepth: Bool = false
    var onInteract: () -> Void = {}
    @State private var showPopover = false

    var body: some View {
        Button {
            onInteract()
            showPopover.toggle()
        } label: {
            Image(systemName: "textformat.size")
        }
        .help("Subtitle style")
        .popover(isPresented: $showPopover) {
            VStack(alignment: .leading, spacing: 14) {
                Label("Subtitle style", systemImage: "textformat.size").font(.headline)
                SubtitleStyleControls(showStereoDepth: showStereoDepth, onInteract: onInteract)
            }
            .frame(width: 380)
            .padding(22)
        }
    }
}
#endif
