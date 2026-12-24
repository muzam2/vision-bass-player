import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var jellyfin: JellyfinClient
    @EnvironmentObject private var plex: PlexClient
    @EnvironmentObject private var youtube: YouTubeClient
    @EnvironmentObject private var nas: NASClient
    @EnvironmentObject private var bassLink: BassLink
    @ObservedObject private var routeProfiles = BassRouteProfiles.shared
    @State private var showCalibration = false
    @State private var jfPassword = ""
    @State private var showAddShare = false
    @State private var showYouTubeSignIn = false
    @AppStorage("diag.uploadURL") private var diagUploadURL = "http://192.168.0.191:8799/log"
    @AppStorage("diag.live") private var diagLive = false
    @AppStorage(FramePacing.timestampedKey) private var timestampedFrames = false
    @ObservedObject private var stallTest = MainThreadStallTest.shared
    @State private var diagShow = false
    @State private var diagStatus: String?
    @State private var diagBusy = false
    @ObservedObject private var picture = PictureAdjustments.shared

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Form {
                    playback
                    pictureSection
                    jellyfinSection
                    plexSection
                    youtubeSection
                    nasSection
                    subwoofer
                    diagnostics
                    about
                }
                #if !os(tvOS)
                .formStyle(.grouped)
                #endif
                .task {
                    // CI screenshots: BASSPLAYER_SETTINGS_SECTION=diagnostics lands on the
                    // switches near the end of the form.
                    guard ProcessInfo.processInfo.environment["BASSPLAYER_SETTINGS_SECTION"] == "diagnostics" else { return }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    proxy.scrollTo("framePacing", anchor: .center)
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showAddShare) { NASShareEditor() }
            .sheet(isPresented: $showCalibration) {
                NavigationStack {
                    BassCalibrationView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showCalibration = false }
                            }
                        }
                }
            }
            #if canImport(WebKit)
            .sheet(isPresented: $showYouTubeSignIn) { YouTubeSignInView() }
            #endif
        }
    }

    // MARK: Sections

    private var pictureSection: some View {
        Section {
            NavigationLink {
                PictureAdjustmentView()
            } label: {
                LabeledContent {
                    Text(picture.values.isNeutral ? "Off" : "On")
                } label: {
                    Label("Picture adjustment", systemImage: "slider.horizontal.3")
                }
            }
            #if canImport(MetalFX)
            if #available(visionOS 1.0, tvOS 27.2, *) {
                Toggle("4K upscaling for films and YouTube (MetalFX)", isOn: $picture.upscaleFilms)
            }
            #endif
        } header: {
            Label("Picture", systemImage: "photo.tv")
        } footer: {
            Text("Brightness, contrast, saturation, gamma and sharpness for films and Remote Play. 4K upscaling sharpens anything below 4K in the film player (Remote Play has its own switch); it costs GPU time and memory, so leave it off if the headset runs warm.")
        }
    }

    private static let languageChoices: [(code: String, name: String)] = [
        ("", "Auto"),
        ("en", "English"),
        ("ja", "Japanese"),
        ("es", "Spanish"),
        ("fr", "French"),
        ("de", "German"),
        ("ko", "Korean"),
        ("zh", "Chinese"),
        ("it", "Italian"),
        ("hi", "Hindi"),
        ("ar", "Arabic"),
        ("pt", "Portuguese"),
    ]

    private var playback: some View {
        Section {
            Picker("Player", selection: $library.backend) {
                ForEach(PlayerBackend.allCases) { Text($0.label).tag($0) }
            }
            #if os(visionOS)
            Toggle("Open films directly in cinema", isOn: $library.autoOpenCinema)
            #endif
            Toggle("Show TV episodes by default", isOn: $library.showEpisodes)
            Toggle("Resume where you left off", isOn: $library.resumePlayback)
            Toggle("Autoplay next item", isOn: $library.autoplayNext)
            Picker("Preferred audio language", selection: $library.preferredAudioLanguage) {
                ForEach(Self.languageChoices, id: \.code) { lang in
                    Text(lang.name).tag(lang.code)
                }
            }
            Picker("Preferred subtitle language", selection: $library.preferredSubtitleLanguage) {
                ForEach(Self.languageChoices, id: \.code) { lang in
                    Text(lang.name).tag(lang.code)
                }
            }
            Picker("Subtitles default", selection: $library.subtitleMode) {
                ForEach(SubtitlePreferenceMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            SleepTimerRow()
        } header: {
            Label("Playback", systemImage: "play.circle")
        }
    }

    private var jellyfinSection: some View {
        Section {
            StatusRow(connected: jellyfin.isSignedIn, text: library.status(of: .jellyfin))
            TextField("Server, e.g. http://192.168.1.10:8096", text: $jellyfin.serverURL)
                #if !os(tvOS)
                .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                #endif
            TextField("Username", text: $jellyfin.username)
                #if !os(tvOS)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                #endif
            SecureField("Password", text: $jfPassword)
            if jellyfin.isSignedIn {
                Button("Sign out", role: .destructive) { jellyfin.signOut() }
            } else {
                Button {
                    Task {
                        await jellyfin.signIn(password: jfPassword)
                        if jellyfin.isSignedIn { jfPassword = "" }
                    }
                } label: {
                    if jellyfin.isBusy { ProgressView() } else { Text("Sign in") }
                }
                .disabled(jellyfin.isBusy || jellyfin.serverURL.isEmpty || jellyfin.username.isEmpty)
            }
            if let err = jellyfin.errorMessage { ErrorText(err) }
        } header: {
            Label("Jellyfin", systemImage: AppTab.jellyfin.systemImage)
        }
    }

    private var plexSection: some View {
        Section {
            StatusRow(connected: plex.isSignedIn && plex.hasServer, text: library.status(of: .plex))
            if plex.isSignedIn {
                if !plex.servers.isEmpty {
                    Picker("Server", selection: Binding(
                        get: { plex.servers.first { $0.name == plex.serverName } },
                        set: { if let s = $0 { plex.select(server: s) } }
                    )) {
                        ForEach(plex.servers) { Text($0.name).tag(Optional($0)) }
                    }
                }
                Button { Task { await plex.discoverServers() } } label: {
                    if plex.isBusy { ProgressView() } else { Text(plex.servers.isEmpty ? "Find my servers" : "Refresh servers") }
                }
                .disabled(plex.isBusy)
                Button("Sign out", role: .destructive) { plex.signOut() }
            } else if plex.isAwaitingPin, let code = plex.pinCode {
                VStack(alignment: .leading, spacing: 8) {
                    Text("On any device open plex.tv/link and enter")
                    Text(code).font(.system(size: 40, weight: .bold, design: .monospaced)).tracking(6)
                    ProgressView("Waiting for you to link…")
                }
                Button("Cancel") { plex.cancelPinSignIn() }
            } else if plex.isAwaitingPin {
                ProgressView("Requesting code…")
            } else {
                Button("Sign in with plex.tv") { plex.beginPinSignIn() }
                Text("You'll get a 4-letter code to type into plex.tv/link on your phone. The app never sees your password.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let err = plex.errorMessage { ErrorText(err) }
        } header: {
            Label("Plex", systemImage: AppTab.plex.systemImage)
        }
    }

    private var youtubeSection: some View {
        Section {
            Picker("Max quality", selection: $youtube.maxHeight) {
                ForEach(YouTubeClient.maxHeightChoices, id: \.self) { h in
                    Text(h == 2160 ? "4K (2160p)" : "\(h)p").tag(h)
                }
            }
            Toggle("HDR when available", isOn: $youtube.preferHDR)
            Toggle("SponsorBlock (skip sponsors, intros, outros)", isOn: $youtube.sponsorBlockEnabled)
            #if canImport(WebKit)
            StatusRow(connected: youtube.account.isSignedIn, text: youtube.account.isSignedIn ? "Google account signed in" : "No account")
            if youtube.account.isSignedIn {
                Button("Sign out of YouTube", role: .destructive) { Task { await youtube.signOutAccount() } }
            } else {
                Button("Sign in to YouTube") { showYouTubeSignIn = true }
            }
            Text("Signing in lists your Home, Subscriptions, History and playlists. Streams still come straight from YouTube's player API, anonymously, so there are no ads and nothing about playback touches the account.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("No account. Streams come straight from YouTube's player API, so there are no ads.")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
        } header: {
            Label("YouTube", systemImage: AppTab.youtube.systemImage)
        }
    }

    private var nasSection: some View {
        Section {
            if nas.shares.isEmpty {
                Text("No shares yet.").foregroundStyle(.secondary)
            }
            ForEach(nas.shares) { share in
                VStack(alignment: .leading, spacing: 2) {
                    Text(share.name).font(.headline)
                    Text("\(share.kind.label) · \(share.address)\(share.username.isEmpty ? " · guest" : " · \(share.username)")")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .contextMenu {
                    Button("Remove", role: .destructive) { nas.remove(share) }
                }
            }
            .onDelete { idx in idx.map { nas.shares[$0] }.forEach { nas.remove($0) } }
            Button { showAddShare = true } label: { Label("Add share", systemImage: "plus") }
        } header: {
            Label("NAS", systemImage: AppTab.nas.systemImage)
        } footer: {
            Text("SMB (Windows/Synology/Unraid shares) or WebDAV. Files play directly over the network.")
        }
    }

    private var subwoofer: some View {
        Section {
            StatusRow(connected: bassLink.state == .connected,
                      text: bassLink.state == .connected ? (bassLink.peripheralName ?? "Receiver") : bassLink.state.rawValue.capitalized)
            if bassLink.state == .off {
                Button("Connect") { bassLink.start() }
            } else {
                Button("Disconnect", role: .destructive) { bassLink.stop() }
            }
            Toggle("Mute sub", isOn: $bassLink.muted)
            Picker("Sub level", selection: $bassLink.levelDb) {
                ForEach(BassLink.levelSteps, id: \.self) { Text(BassLink.levelLabel($0)).tag($0) }
            }
            if bassLink.levelDb >= 8 {
                Label("High software boost (+\(Int(bassLink.levelDb)) dB) — turn up the subwoofer's own gain knob to avoid limiting.", systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            #if os(tvOS)
            AdjustRow(title: "Receiver delay", value: bassLink.extraDelayMs, unit: "ms",
                      minus: { bassLink.extraDelayMs = max(0, bassLink.extraDelayMs - 10) },
                      plus: { bassLink.extraDelayMs = min(400, bassLink.extraDelayMs + 10) })
            AdjustRow(title: "Bass lead (\(routeProfiles.currentRouteName))", value: routeProfiles.currentLeadMs, unit: "ms",
                      minus: { routeProfiles.setLeadMs(routeProfiles.currentLeadMs - 10) },
                      plus: { routeProfiles.setLeadMs(routeProfiles.currentLeadMs + 10) })
            #else
            Stepper("Receiver delay: \(bassLink.extraDelayMs) ms", value: $bassLink.extraDelayMs, in: 0...400, step: 10)
            Stepper("Bass lead (\(routeProfiles.currentRouteName)): \(routeProfiles.currentLeadMs) ms",
                    value: Binding(
                        get: { routeProfiles.currentLeadMs },
                        set: { routeProfiles.setLeadMs($0) }
                    ),
                    in: 0...300, step: 10)
            #endif
            if routeProfiles.savedRoutes.count > 1 {
                ForEach(routeProfiles.savedRoutes, id: \.name) { entry in
                    LabeledContent(
                        entry.name == routeProfiles.currentRouteName ? "\(entry.name) (active)" : entry.name,
                        value: "\(entry.leadMs) ms"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
            Button {
                showCalibration = true
            } label: {
                Label("Calibrate subwoofer sync & tone…", systemImage: "tuningfork")
            }
            Text("Thump before the explosion? Raise receiver delay. Thump after? Raise bass lead (holds the headset audio and picture back so the sub catches up). Bass lead is saved per audio output route.")
                .font(.footnote).foregroundStyle(.secondary)
        } header: {
            Label("Subwoofer receiver", systemImage: "hifispeaker")
        }
    }

    private var diagnostics: some View {
        Section {
            BassStatsReader(stats: bassLink.stats) {
                LabeledContent("Packets sent", value: "\(bassLink.packetsSent)")
                LabeledContent("Packets dropped (link busy)", value: "\(bassLink.packetsDropped)")
                LabeledContent("Send queue peak", value: "\(bassLink.sendQueuePeak) packets")
                LabeledContent("Receiver buffer", value: "\(bassLink.receiverBufferFill) samples")
                LabeledContent("Receiver underruns", value: "\(bassLink.receiverUnderruns)")
            }
            #if !os(tvOS)
            TextField("Log receiver, e.g. http://192.168.0.191:8799/log", text: $diagUploadURL)
                .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
            #endif
            // One button per row: in a Form, several plain buttons in one row all fire on a
            // single tap (which is how "Send log" used to clear the log before sending it).
            Button {
                diagBusy = true
                Task {
                    defer { diagBusy = false }
                    guard let url = URL(string: diagUploadURL) else { diagStatus = "Bad receiver address"; return }
                    do { diagStatus = "Sent: " + (try await DiagLog.shared.upload(to: url)) }
                    catch { diagStatus = "Send failed: \(error.localizedDescription)" }
                }
            } label: {
                if diagBusy { ProgressView() } else { Label("Send log to computer", systemImage: "paperplane") }
            }
            .disabled(diagBusy)
            Toggle("Stream log live to computer", isOn: $diagLive)
                .onChange(of: diagLive, initial: true) { _, on in
                    DiagLog.shared.setLive(url: on ? URL(string: diagUploadURL) : nil)
                }
                .onChange(of: diagUploadURL) { _, urlString in
                    if diagLive {
                        DiagLog.shared.setLive(url: URL(string: urlString))
                    }
                }
            Toggle("Timestamped frame pacing", isOn: $timestampedFrames)
                .id("framePacing")
            Text("FFmpeg player only. Off: each frame is drawn from the app's main thread, as before. On: frames are queued ahead with their timestamps and the system shows them on the audio clock. Applies within a second, also to a film that is playing. The cinema screen, Dolby Vision profile 5 and some 10-bit video always use the old way; the log says which one ran (\"frame pacing:\" and \"render: mode\").")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Stall test (blocks the main thread)", isOn: $stallTest.isOn)
            Text("Freezes the app's main thread for 200 ms every 2 s while a film plays, to compare the two pacing modes in the log. Buttons respond late while it is on. Always off again when the app starts.")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Show log", isOn: $diagShow)
            if let diagStatus { Text(diagStatus).font(.footnote).foregroundStyle(.secondary) }
            if diagShow {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(DiagLog.shared.lineCount) lines · stream \(DiagLog.shared.liveStatus)")
                            .font(.footnote).foregroundStyle(.secondary)
                        ScrollViewReader { proxy in
                            ScrollView {
                                Text(DiagLog.shared.tail(120))
                                    .font(.system(size: 11, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    #if !os(tvOS)
                                    .textSelection(.enabled)
                                    #endif
                                Color.clear.frame(height: 1).id("end")
                            }
                            .onAppear { proxy.scrollTo("end") }
                        }
                        .frame(height: 320)
                    }
                }
                Button("Clear log", role: .destructive) { DiagLog.shared.clear() }
            }
        } header: {
            Label("Diagnostics", systemImage: "waveform.path.ecg")
        } footer: {
            Text("The log holds the app's and the player's recent messages (no account details). \"Send\" posts it to a computer on your network running tools/diag_receiver.py.")
        }
    }

    private var about: some View {
        Section {
            LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?")
            LabeledContent("Player", value: "KSPlayer · FFmpeg 9.1 (patched)")
            if let expiry = SideloadExpiry.current {
                LabeledContent("Sideload certificate") {
                    Text(expiry.summaryText)
                        .foregroundStyle(expiry.isExpiringSoon ? Color.orange : Color.secondary)
                }
            }
            Text("Free-account sideloads expire after 7 days; reinstall from iloader to renew.")
                .font(.footnote).foregroundStyle(.secondary)
        } header: {
            Label("About", systemImage: "info.circle")
        }
    }
}

// MARK: - Rows

struct StatusRow: View {
    let connected: Bool
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(connected ? Color.green : Color.secondary.opacity(0.5)).frame(width: 10, height: 10)
            Text(text).lineLimit(1)
            Spacer()
            Text(connected ? "Connected" : "Off").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct ErrorText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
    }
}

#if os(tvOS)
/// tvOS has no Stepper; two buttons do the job.
struct AdjustRow: View {
    let title: String
    let value: Int
    let unit: String
    let minus: () -> Void
    let plus: () -> Void
    var body: some View {
        HStack {
            Text("\(title): \(value) \(unit)")
            Spacer()
            Button("−10", action: minus).buttonStyle(.bordered)
            Button("+10", action: plus).buttonStyle(.bordered)
        }
    }
}
#endif

struct SleepTimerRow: View {
    @EnvironmentObject private var library: LibraryStore
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if let end = library.sleepTimerEnd, end > context.date {
                HStack {
                    let mins = max(1, Int(ceil(end.timeIntervalSince(context.date) / 60)))
                    Text("Sleep timer: \(mins) min left")
                    Spacer()
                    Button("Off") { library.sleepTimerEnd = nil }
                        .buttonStyle(.bordered)
                }
            } else {
                Picker("Sleep timer", selection: Binding(
                    get: { 0 },
                    set: { mins in
                        library.sleepTimerEnd = mins > 0 ? Date().addingTimeInterval(TimeInterval(mins * 60)) : nil
                    }
                )) {
                    Text("Off").tag(0)
                    Text("30 min").tag(30)
                    Text("60 min").tag(60)
                    Text("90 min").tag(90)
                }
            }
        }
    }
}

/// Small always-visible strip showing the sub link (visionOS scene ornament).
struct BassStatusOrnament: View {
    @EnvironmentObject private var bassLink: BassLink

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: bassLink.state == .connected ? "hifispeaker.fill" : "hifispeaker")
                .foregroundStyle(bassLink.state == .connected ? .green : .secondary)
            Text(bassLink.state == .connected ? "Sub connected" : bassLink.state.rawValue.capitalized)
            if bassLink.state == .off {
                Button("Connect sub") { bassLink.start() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        #if os(visionOS)
        .glassBackgroundEffect()
        #else
        .background(.regularMaterial, in: Capsule())
        #endif
    }
}
