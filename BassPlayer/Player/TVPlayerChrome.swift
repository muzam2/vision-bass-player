#if os(tvOS)
import SwiftUI
import AVFoundation
import KSPlayer

/// Siri Remote–first full-screen player UI on tvOS, wrapping KSPlayer's bare video view.
/// All overlays auto-hide while playing so nothing burns into OLED screens.
struct TVPlayerChrome: View {
    let item: MediaItem
    let url: URL
    @ObservedObject var playback: PlaybackController
    @ObservedObject var session: FFmpegSession
    var onNextEpisode: (() -> Void)? = nil

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var bassLink: BassLink
    @Environment(\.dismiss) private var dismiss

    @State private var showControls = true
    @State private var showDrawer = false
    @State private var hideTask: Task<Void, Never>?
    @State private var seekToast: String?
    @State private var toastTask: Task<Void, Never>?
    @AppStorage("player.showRemaining") private var showRemaining = false

    private var chapters: [Chapter] {
        _ = playback.state
        return playback.chapters
    }

    private var hasHiddenPrompt: Bool {
        guard !showControls, !showDrawer else { return false }
        if session.activeIntroEnd != nil { return true }
        return session.inCreditsOrEnding && onNextEpisode != nil && playback.knownNextEpisode(after: item, library: library) != nil
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            KSVideoPlayer(coordinator: playback.coordinator, url: url, options: session.options)
                .ignoresSafeArea()

            SubtitleOverlay(model: playback.coordinator.subtitleModel, base: 44)
                .padding(.bottom, showControls ? 220 : 64)

            if playback.state == .error {
                errorPanel
            } else {
                // Invisible focus catcher when controls are hidden so Siri Remote directional
                // gestures seek left/right, open the drawer on down, or reveal transport on up.
                if !showControls && !showDrawer && !hasHiddenPrompt {
                    Color.clear
                        .contentShape(Rectangle())
                        .focusable()
                        .onMoveCommand { dir in
                            handleHiddenMove(dir)
                        }
                        .onTapGesture {
                            showControls = true
                            scheduleHide()
                        }
                }

                if let toast = seekToast {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.title3.weight(.semibold).monospacedDigit())
                            .padding(.horizontal, 24)
                            .padding(.vertical, 12)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 120)
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

                if showControls && !showDrawer {
                    controlsOverlay
                        .transition(.opacity)
                }

                if hasHiddenPrompt {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            hiddenPromptPill
                        }
                    }
                    .padding(.horizontal, 60)
                    .padding(.bottom, 60)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showControls)
        .toolbar(.hidden, for: .navigationBar)
        .onPlayPauseCommand {
            playback.togglePlayPause()
            showControls = true
            scheduleHide()
        }
        .onExitCommand {
            if showDrawer {
                showDrawer = false
                scheduleHide()
            } else if showControls {
                showControls = false
                hideTask?.cancel()
            } else {
                playback.end()
                dismiss()
            }
        }
        .onChange(of: playback.state, initial: true) { _, state in
            switch state {
            case .bufferFinished:
                if showControls && !showDrawer { scheduleHide() }
            case .paused, .error, .playedToTheEnd:
                showControls = true
                hideTask?.cancel()
            default:
                break
            }
        }
        .onAppear {
            showControls = true
            scheduleHide()
            MediaControlInput.shared.activate(owner: "tv-player", handlers: .init(
                onTogglePlayPause: { playback.togglePlayPause(); showControls = true; scheduleHide() },
                onSkip: { delta in
                    playback.coordinator.skip(interval: delta)
                    flashToast(delta > 0 ? "+\(delta) s" : "\(delta) s")
                },
                onToggleHUD: {
                    showControls.toggle()
                    if showControls { scheduleHide() }
                },
                onRecentre: { showDrawer.toggle() }
            ))
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
            toastTask?.cancel()
            toastTask = nil
            MediaControlInput.shared.deactivate(owner: "tv-player")
        }
        .onChange(of: showDrawer) { _, open in if !open, showControls { scheduleHide() } }
        .sheet(isPresented: $showDrawer) {
            TVPlayerDrawer(
                item: item,
                playback: playback,
                subtitleModel: playback.coordinator.subtitleModel,
                session: session,
                chapters: chapters,
                onDismiss: { showDrawer = false }
            )
            .environmentObject(library)
            .environmentObject(bassLink)
        }
    }

    private func handleHiddenMove(_ direction: MoveCommandDirection) {
        switch direction {
        case .left:
            playback.coordinator.skip(interval: -10)
            flashToast("−10 s")
        case .right:
            playback.coordinator.skip(interval: 10)
            flashToast("+10 s")
        case .down:
            hideTask?.cancel()
            showDrawer = true
        case .up:
            showControls = true
            scheduleHide()
        @unknown default:
            break
        }
    }

    private func flashToast(_ text: String) {
        seekToast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            seekToast = nil
        }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            if playback.state == .bufferFinished && !showDrawer {
                showControls = false
            }
        }
    }

    private var controlsOverlay: some View {
        VStack {
            // Auto-hiding top bar: title + live bass/backend chip (no permanent burn-in).
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    if let sub = item.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if playback.stopAfterCurrentItem {
                    Label("Stops after episode", systemImage: "moon.zzz.fill")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                } else if let end = library.sleepTimerEnd, end > Date() {
                    Label("Sleep \(end.formatted(date: .omitted, time: .shortened))", systemImage: "moon.zzz.fill")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
                BassStatusChip(session: session)
            }
            .padding(.horizontal, 60)
            .padding(.top, 44)
            .padding(.bottom, 20)
            .background(
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .top)
            )

            Spacer()

            // Auto-hiding bottom transport bar.
            VStack(spacing: 18) {
                TVProgressBar(
                    timemodel: playback.coordinator.timemodel,
                    chapters: chapters,
                    playbackRate: playback.coordinator.playbackRate,
                    showRemaining: $showRemaining
                )

                HStack(spacing: 24) {
                    Button {
                        scheduleHide()
                        playback.coordinator.skip(interval: -10)
                    } label: {
                        Label("−10s", systemImage: "gobackward.10")
                    }

                    Button {
                        scheduleHide()
                        playback.togglePlayPause()
                    } label: {
                        Label(
                            playback.state.isPlaying ? "Pause" : "Play",
                            systemImage: playback.state.isPlaying ? "pause.fill" : "play.fill"
                        )
                    }

                    Button {
                        scheduleHide()
                        playback.coordinator.skip(interval: 30)
                    } label: {
                        Label("+30s", systemImage: "goforward.30")
                    }

                    if let next = playback.knownNextEpisode(after: item, library: library), let onNextEpisode {
                        Button {
                            scheduleHide()
                            onNextEpisode()
                        } label: {
                            Label("Next: \(next.episodeCode)", systemImage: "forward.end.fill")
                        }
                    }

                    if session.activeIntroEnd != nil {
                        Button {
                            scheduleHide()
                            session.skipIntro()
                        } label: {
                            Label("Skip Intro", systemImage: "forward.fill")
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if playback.state == .buffering {
                        ProgressView()
                    }

                    Spacer()

                    Button {
                        scheduleHide()
                        showRemaining.toggle()
                    } label: {
                        Image(systemName: showRemaining ? "clock.badge.checkmark" : "clock")
                    }

                    Button {
                        hideTask?.cancel()
                        showDrawer = true
                    } label: {
                        Label("Options", systemImage: "slider.horizontal.3")
                    }
                }
            }
            .padding(.horizontal, 60)
            .padding(.top, 24)
            .padding(.bottom, 44)
            .background(
                LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
    }

    @ViewBuilder
    private var hiddenPromptPill: some View {
        if session.activeIntroEnd != nil {
            HStack(spacing: 12) {
                Button { session.skipIntro() } label: {
                    Label("Skip Intro", systemImage: "forward.fill")
                }
                .buttonStyle(.borderedProminent)
                Button { session.dismissIntro() } label: {
                    Image(systemName: "xmark")
                }
            }
        } else if session.inCreditsOrEnding, let onNextEpisode,
                  let next = playback.knownNextEpisode(after: item, library: library) {
            HStack(spacing: 12) {
                Button { onNextEpisode() } label: {
                    Label("Next: \(next.episodeCode)", systemImage: "forward.end.fill")
                }
                .buttonStyle(.borderedProminent)
                Button { session.dismissCredits() } label: {
                    Image(systemName: "xmark")
                }
            }
        }
    }

    private var errorPanel: some View {
        VStack(spacing: 20) {
            Label("Can't play this", systemImage: "exclamationmark.triangle")
                .font(.title2.weight(.semibold))
            Text(playback.lastError ?? "The stream could not be opened.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 640)
            HStack(spacing: 20) {
                Button("Try again") {
                    let again = item
                    playback.end()
                    dismiss()
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        library.play(again)
                    }
                }
                .buttonStyle(.borderedProminent)
                Button("Close") {
                    playback.end()
                    dismiss()
                }
            }
        }
        .padding(36)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
    }
}

/// Progress bar with chapter tick marks, active chapter name, and remaining/"Ends at" display.
private struct TVProgressBar: View {
    @ObservedObject var timemodel: ControllerTimeModel
    let chapters: [Chapter]
    let playbackRate: Float
    @Binding var showRemaining: Bool

    private var fraction: Double {
        guard timemodel.totalTime > 0 else { return 0 }
        return min(1, max(0, Double(timemodel.currentTime) / Double(timemodel.totalTime)))
    }

    private var activeChapterTitle: String? {
        guard !chapters.isEmpty else { return nil }
        let t = Double(timemodel.currentTime)
        if let ch = chapters.first(where: { t >= $0.start && t < $0.end }) ?? chapters.last(where: { t >= $0.start }) {
            let trimmed = ch.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private var rightText: String {
        let total = max(0, timemodel.totalTime)
        guard showRemaining, total > 0 else {
            return TrackLabel.clock(total)
        }
        let rem = max(0, total - timemodel.currentTime)
        let rate = Double(max(0.25, playbackRate))
        let end = Date().addingTimeInterval(Double(rem) / rate)
        return "−\(TrackLabel.clock(rem)) · Ends at \(end.formatted(date: .omitted, time: .shortened))"
    }

    var body: some View {
        VStack(spacing: 8) {
            if let title = activeChapterTitle {
                HStack {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.25))
                        .frame(height: 8)
                    Capsule()
                        .fill(.white)
                        .frame(width: geo.size.width * fraction, height: 8)
                    if !chapters.isEmpty && timemodel.totalTime > 0 {
                        let total = Double(timemodel.totalTime)
                        ForEach(Array(chapters.enumerated()), id: \.offset) { _, ch in
                            if ch.start > 1 && ch.start < total - 1 {
                                Capsule()
                                    .fill(.black.opacity(0.75))
                                    .frame(width: 3, height: 12)
                                    .offset(x: geo.size.width * (ch.start / total))
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 14)

            HStack {
                Text(TrackLabel.clock(timemodel.currentTime))
                Spacer()
                Text(rightText).foregroundStyle(.secondary)
            }
            .font(.callout.monospacedDigit())
        }
    }
}

/// Siri Remote Info & Settings Drawer (swipe down / Options button).
private struct TVPlayerDrawer: View {
    enum SectionTab: String, CaseIterable, Identifiable {
        case info = "Info"
        case subtitles = "Subtitles"
        case audio = "Audio"
        case subwoofer = "Subwoofer"
        case chapters = "Chapters"
        case picture = "Picture"
        case stereo = "3D"
        var id: String { rawValue }
    }

    let item: MediaItem
    @ObservedObject var playback: PlaybackController
    @ObservedObject var subtitleModel: SubtitleModel
    @ObservedObject var session: FFmpegSession
    let chapters: [Chapter]
    let onDismiss: () -> Void

    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var bassLink: BassLink
    @State private var selectedTab: SectionTab = .subtitles
    @State private var selectionRev = 0

    private var visibleTabs: [SectionTab] {
        SectionTab.allCases.filter { $0 != .chapters || !chapters.isEmpty }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Picker("Section", selection: $selectedTab) {
                    ForEach(visibleTabs) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 40)

                Form {
                    switch selectedTab {
                    case .info:
                        infoSection
                    case .subtitles:
                        subtitlesSection
                    case .audio:
                        audioSection
                    case .subwoofer:
                        subwooferSection
                    case .chapters:
                        chaptersSection
                    case .picture:
                        Section("Picture adjustment") {
                            PictureAdjustmentControls()
                        }
                    case .stereo:
                        stereoSection
                    }
                }
            }
            .navigationTitle(item.title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { onDismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var infoSection: some View {
        Section("Details") {
            LabeledContent("Title", value: item.title)
            if let sub = item.subtitle, !sub.isEmpty {
                LabeledContent("Info", value: sub)
            }
            if !item.formatBadge.isEmpty {
                LabeledContent("Format", value: item.formatBadge)
            }
            if let rt = item.runtimeText {
                LabeledContent("Runtime", value: rt)
            }
            if let overview = item.overview, !overview.isEmpty {
                Text(overview).foregroundStyle(.secondary)
            }
        }
        Section("Playback speed") {
            Picker("Speed", selection: Binding(
                get: { playback.coordinator.playbackRate },
                set: { playback.coordinator.playbackRate = $0 }
            )) {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0] as [Float], id: \.self) { r in
                    Text(r == 1 ? "Normal" : String(format: "%g×", r)).tag(r)
                }
            }
        }
        Section("Sleep timer") {
            Button {
                library.sleepTimerEnd = nil
                playback.stopAfterCurrentItem = false
            } label: {
                let off = library.sleepTimerEnd == nil && !playback.stopAfterCurrentItem
                HStack { Text("Off"); Spacer(); if off { Image(systemName: "checkmark") } }
            }
            Button {
                library.sleepTimerEnd = nil
                playback.stopAfterCurrentItem = true
            } label: {
                HStack { Text("End of episode"); Spacer(); if playback.stopAfterCurrentItem { Image(systemName: "checkmark") } }
            }
            ForEach([30, 60, 90], id: \.self) { mins in
                Button("In \(mins) minutes") {
                    playback.stopAfterCurrentItem = false
                    library.sleepTimerEnd = Date().addingTimeInterval(Double(mins * 60))
                }
            }
        }
    }

    @ViewBuilder
    private var subtitlesSection: some View {
        let model = subtitleModel
        let _ = selectionRev
        Section("Track") {
            Button {
                selectSubtitle(nil)
            } label: {
                HStack {
                    Text("Off")
                    Spacer()
                    if model.selectedSubtitleInfo == nil { Image(systemName: "checkmark") }
                }
            }
            ForEach(model.subtitleInfos, id: \.subtitleID) { info in
                Button {
                    selectSubtitle(info)
                } label: {
                    HStack {
                        Text(subtitleName(info))
                        Spacer()
                        if model.selectedSubtitleInfo?.subtitleID == info.subtitleID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Button {
                if let ds = playback.coordinator.playerLayer?.player.subtitleDataSouce {
                    model.addSubtitle(dataSouce: ds)
                }
                if !item.subtitleURLs.isEmpty {
                    model.addSubtitle(dataSouce: URLSubtitleDataSouce(urls: item.subtitleURLs))
                }
                selectionRev &+= 1
            } label: {
                Label("Rescan tracks", systemImage: "arrow.clockwise")
            }
        }
        Section("Timing offset") {
            HStack(spacing: 16) {
                Text(String(format: "%+.1f s", model.subtitleDelay))
                    .monospacedDigit()
                    .frame(minWidth: 90, alignment: .leading)
                Spacer()
                Button("−0.5s") { adjustSubtitleDelay(-0.5) }.buttonStyle(.bordered)
                Button("−0.1s") { adjustSubtitleDelay(-0.1) }.buttonStyle(.bordered)
                Button("Reset") { setSubtitleDelay(0) }.buttonStyle(.bordered)
                Button("+0.1s") { adjustSubtitleDelay(0.1) }.buttonStyle(.bordered)
                Button("+0.5s") { adjustSubtitleDelay(0.5) }.buttonStyle(.bordered)
            }
        }
        Section("Appearance") {
            SubtitleStyleControls(showStereoDepth: false)
        }
    }

    @ViewBuilder
    private var audioSection: some View {
        let _ = selectionRev
        let tracks = playback.coordinator.playerLayer?.player.tracks(mediaType: .audio) ?? []
        Section("Audio track") {
            if tracks.isEmpty {
                Text("No audio tracks reported").foregroundStyle(.secondary)
            }
            ForEach(tracks, id: \.trackID) { track in
                Button {
                    playback.coordinator.playerLayer?.player.select(track: track)
                    selectionRev &+= 1
                    DiagLog.log("audio → \(track.trackID) \(track.name)", "player")
                } label: {
                    HStack {
                        Text(TrackLabel.audio(track))
                        Spacer()
                        if track.isEnabled { Image(systemName: "checkmark") }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var subwooferSection: some View {
        Section("BLE Subwoofer") {
            HStack {
                Text("Sub level")
                Spacer()
                Text(BassLink.levelLabel(bassLink.levelDb)).foregroundStyle(.secondary).monospacedDigit()
                Button("−") { bassLink.levelDb = max(-12, bassLink.levelDb - 2) }.buttonStyle(.bordered)
                Button("+") { bassLink.levelDb = min(12, bassLink.levelDb + 2) }.buttonStyle(.bordered)
            }
            Toggle("Mute subwoofer", isOn: $bassLink.muted)
            HStack {
                Text("Sub delay")
                Spacer()
                Text("\(bassLink.extraDelayMs) ms").foregroundStyle(.secondary).monospacedDigit()
                Button("−10") { bassLink.extraDelayMs = max(0, bassLink.extraDelayMs - 10) }.buttonStyle(.bordered)
                Button("+10") { bassLink.extraDelayMs = min(400, bassLink.extraDelayMs + 10) }.buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var chaptersSection: some View {
        Section("Chapters") {
            let now = Double(playback.coordinator.timemodel.currentTime)
            ForEach(Array(chapters.enumerated()), id: \.offset) { idx, ch in
                let active = now >= ch.start && (now < ch.end || idx == chapters.count - 1)
                Button {
                    playback.coordinator.seek(time: ch.start)
                    onDismiss()
                } label: {
                    HStack {
                        Text(TrackLabel.clock(Int(max(0, ch.start))))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text(ch.title.isEmpty ? "Chapter \(idx + 1)" : ch.title)
                        Spacer()
                        if active { Image(systemName: "checkmark") }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var stereoSection: some View {
        Section("3D Format") {
            let detected = item.stereo?.label ?? "2D"
            Picker("3D format", selection: Binding(
                get: { library.stereoOverride(for: item) },
                set: { library.setStereoOverride($0, for: item) }
            )) {
                Text("Auto (\(detected))").tag(StereoFormat.auto)
                ForEach(StereoFormat.allCases.filter { $0 != .auto }) { Text($0.label).tag($0) }
            }
        }
    }

    private func subtitleName(_ info: any SubtitleInfo) -> String {
        if let t = info as? FFmpegAssetTrack { return TrackLabel.subtitle(t) }
        return String(info.name.prefix(36))
    }

    private func selectSubtitle(_ info: (any SubtitleInfo)?) {
        let model = playback.coordinator.subtitleModel
        if let track = info as? MediaPlayerTrack {
            playback.coordinator.playerLayer?.player.select(track: track)
        }
        model.selectedSubtitleInfo = info
        selectionRev &+= 1
        DiagLog.log("subtitle → \(info?.name ?? "off")", "player")
    }

    private func adjustSubtitleDelay(_ delta: Double) {
        let next = ((playback.coordinator.subtitleModel.subtitleDelay + delta) * 10).rounded() / 10
        setSubtitleDelay(next)
    }

    private func setSubtitleDelay(_ value: Double) {
        let model = playback.coordinator.subtitleModel
        model.subtitleDelay = value
        selectionRev &+= 1
        model.objectWillChange.send()
        if let t = playback.coordinator.playerLayer?.player.currentPlaybackTime {
            _ = model.subtitle(currentTime: t)
        }
        DiagLog.log(String(format: "subtitle delay → %+.1f s", value), "player")
    }
}
#endif
