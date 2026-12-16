import SwiftUI

/// Sub level while watching: −12…+12 dB and mute, applied at once (films, YouTube, Remote Play).
struct BassLevelMenu: View {
    @EnvironmentObject private var bassLink: BassLink

    var body: some View {
        Menu {
            Picker("Sub level", selection: $bassLink.levelDb) {
                ForEach(BassLink.levelSteps, id: \.self) { db in
                    Text(BassLink.levelLabel(db)).tag(db)
                }
            }
            if bassLink.levelDb >= 8 {
                Button {} label: {
                    Label("High boost — raise sub amp gain instead", systemImage: "exclamationmark.triangle")
                }
                .disabled(true)
            }
            Toggle("Mute sub", isOn: $bassLink.muted)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: bassLink.muted ? "speaker.slash.fill" : "hifispeaker.fill")
                if !bassLink.muted, bassLink.levelDb != 0 {
                    Text(String(format: "%+.0f", bassLink.levelDb)).font(.caption.monospacedDigit())
                }
                if !bassLink.muted, bassLink.levelDb >= 8 {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
        .help("Sub level")
    }
}
