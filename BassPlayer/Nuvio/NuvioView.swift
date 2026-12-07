import SwiftUI

/// The Nuvio tab: catalogue rows from the installed addons, search, title pages and streams.
struct NuvioView: View {
    @EnvironmentObject private var nuvio: NuvioClient
    @State private var path = NavigationPath()
    @State private var search = ""
    @State private var results: [NuvioRow] = []
    @State private var searching = false
    @State private var showAddons = false

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    #if os(tvOS)
                    TextField("Search films and series", text: $search)
                    #endif
                    if query.isEmpty { home } else { searchResults }
                    ErrorBanner(text: nuvio.errorMessage)
                }
                .padding(.horizontal, Metrics.pagePadding)
                .padding(.vertical, 24)
            }
            .navigationTitle("Nuvio")
            .navigationDestination(for: NuvioRef.self) { NuvioDetailView(ref: $0) }
            .navigationDestination(for: NuvioEpisodeTarget.self) { NuvioStreamsScreen(target: $0) }
            #if !os(tvOS)
            .searchable(text: $search, prompt: "Search films and series")
            #endif
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showAddons = true } label: { Label("Addons", systemImage: "puzzlepiece.extension") }
                }
            }
            .sheet(isPresented: $showAddons) { NuvioAddonsView() }
            .task { await nuvio.loadRows(ifOlderThan: 600) }
            .task(id: query) {
                let current = query
                guard !current.isEmpty else {
                    results = []
                    searching = false
                    return
                }
                try? await Task.sleep(nanoseconds: 450_000_000)   // wait for typing to pause
                guard !Task.isCancelled else { return }
                searching = true
                defer { if query == current || query.isEmpty { searching = false } }
                let found = await nuvio.search(current)
                guard !Task.isCancelled else { return }
                results = found
            }
        }
    }

    @ViewBuilder private var home: some View {
        if !nuvio.hasStreamAddon {
            NuvioHint(showAddons: $showAddons)
        }
        if nuvio.rows.isEmpty {
            if nuvio.isLoadingRows {
                ProgressView("Loading catalogues…").frame(maxWidth: .infinity)
            } else if nuvio.addons.isEmpty {
                Text("No addons yet. Add some under Addons.").foregroundStyle(.secondary)
            }
        }
        ForEach(nuvio.rows) { NuvioRowView(row: $0) }
    }

    @ViewBuilder private var searchResults: some View {
        if searching && results.isEmpty {
            ProgressView("Searching…").frame(maxWidth: .infinity)
        } else if results.isEmpty {
            Text("Nothing found for “\(query)”.").foregroundStyle(.secondary)
        }
        ForEach(results) { NuvioRowView(row: $0) }
    }
}

/// Shown until a stream addon is installed (Cinemeta alone gives titles but no streams).
private struct NuvioHint: View {
    @Binding var showAddons: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Add a stream addon", systemImage: "puzzlepiece.extension").font(.headline)
            Text("Titles come from Cinemeta; streams come from your own addons, the same ones Nuvio uses (AIOStreams, a debrid addon, Torrentio with debrid…). In Nuvio, Settings → Addons shows each addon's link.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Add addons") { showAddons = true }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
    }
}

/// One catalogue as a horizontal poster row.
struct NuvioRowView: View {
    let row: NuvioRow

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: row.title, detail: row.addonName)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: Metrics.spacing) {
                    ForEach(row.items) { meta in
                        NavigationLink(value: NuvioRef(type: meta.type, id: meta.id, name: meta.name, poster: meta.poster)) {
                            NuvioPosterCard(meta: meta).frame(width: Metrics.posterMin)
                        }
                        .cardButtonStyle()
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollClipDisabled()
        }
    }
}

struct NuvioPosterCard: View {
    let meta: NuvioMeta
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Artwork(url: meta.poster, title: meta.name, aspect: 2 / 3)
            Text(meta.name).font(.headline).lineLimit(1)
            Text([meta.releaseInfo, meta.imdbRating.map { "★ \($0)" }].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

/// A series episode picked for streams.
struct NuvioEpisodeTarget: Hashable {
    var meta: NuvioMeta
    var video: NuvioVideo
}

/// A film or series: artwork, details, then streams (film) or seasons and episodes (series).
struct NuvioDetailView: View {
    let ref: NuvioRef
    @EnvironmentObject private var nuvio: NuvioClient
    @State private var meta: NuvioMeta?
    @State private var error: String?
    @State private var season = 1

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if let meta {
                    if meta.isSeries { episodes(meta) } else { NuvioStreamsList(meta: meta, video: nil) }
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.vertical, 24)
        }
        .navigationTitle(ref.name)
        .task(id: ref) {
            do {
                let m = try await nuvio.meta(ref)
                meta = m
                season = m.seasons.first ?? 1
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 28) {
            Artwork(url: meta?.poster ?? ref.poster, title: ref.name, aspect: 2 / 3)
                .frame(width: Metrics.posterMin)
            VStack(alignment: .leading, spacing: 10) {
                Text(meta?.name ?? ref.name).font(.largeTitle.weight(.semibold)).lineLimit(2)
                let facts = [meta?.releaseInfo, meta?.runtime, meta?.imdbRating.map { "IMDb \($0)" }].compactMap { $0 }
                if !facts.isEmpty { Text(facts.joined(separator: " · ")).foregroundStyle(.secondary) }
                if let g = meta?.genres, !g.isEmpty { Text(g.prefix(4).joined(separator: ", ")).font(.callout).foregroundStyle(.secondary) }
                if let d = meta?.description { Text(d).font(.body).lineLimit(8) }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func episodes(_ meta: NuvioMeta) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                SectionHeader(title: "Episodes")
                if meta.seasons.count > 1 {
                    Picker("Season", selection: $season) {
                        ForEach(meta.seasons, id: \.self) { s in Text(s == 0 ? "Specials" : "Season \(s)").tag(s) }
                    }
                    #if !os(tvOS)
                    .pickerStyle(.menu)
                    #endif
                    .fixedSize()
                }
            }
            let list = meta.videos.filter { ($0.season ?? 1) == season }.sorted { ($0.episode ?? 0) < ($1.episode ?? 0) }
            ForEach(list) { v in
                NavigationLink(value: NuvioEpisodeTarget(meta: meta, video: v)) {
                    HStack(alignment: .top, spacing: 18) {
                        Artwork(url: v.thumbnail ?? meta.background, title: v.title, aspect: 16 / 9).frame(width: 240)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(v.episode.map { "\($0). " } ?? "")\(v.title)").font(.headline).lineLimit(2)
                            if let r = v.released?.prefix(10) { Text(String(r)).font(.caption).foregroundStyle(.secondary) }
                            if let o = v.overview { Text(o).font(.callout).foregroundStyle(.secondary).lineLimit(3) }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .cardButtonStyle()
            }
        }
    }
}

/// Streams for one episode.
struct NuvioStreamsScreen: View {
    let target: NuvioEpisodeTarget
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let s = target.video.season, let e = target.video.episode {
                    Text("Season \(s), episode \(e)").foregroundStyle(.secondary)
                }
                if let o = target.video.overview { Text(o).lineLimit(5) }
                NuvioStreamsList(meta: target.meta, video: target.video)
            }
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.vertical, 24)
        }
        .navigationTitle(target.video.title)
    }
}

/// Streams from every addon, grouped by addon, as Nuvio shows them. Tap one to play.
struct NuvioStreamsList: View {
    let meta: NuvioMeta
    let video: NuvioVideo?
    @EnvironmentObject private var nuvio: NuvioClient
    @EnvironmentObject private var library: LibraryStore
    @State private var groups: [NuvioStreamGroup]?
    @State private var resolving: UUID?
    @State private var failure: (id: UUID, text: String)?
    @State private var resolveTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionHeader(title: "Streams", detail: groups.map { g in
                let n = g.reduce(0) { $0 + $1.streams.filter { nuvio.canPlay($0) }.count }
                return "\(n) playable"
            })
            if let groups {
                if groups.allSatisfy({ $0.streams.isEmpty }) {
                    Text(nuvio.hasStreamAddon ? "No addon found a stream for this." : "No stream addon installed yet — add one under Addons.")
                        .foregroundStyle(.secondary)
                }
                ForEach(groups) { g in
                    if !g.streams.isEmpty || g.error != nil {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(g.addonName).font(.title3.weight(.semibold))
                            if let e = g.error { Text(e).font(.caption).foregroundStyle(.secondary) }
                            ForEach(g.streams) { row($0) }
                        }
                    }
                }
            } else {
                ProgressView("Asking your addons…").frame(maxWidth: .infinity)
            }
        }
        .task(id: video?.id ?? meta.id) {
            groups = nil
            groups = await nuvio.streams(type: meta.type, videoId: video?.id ?? meta.id)
        }
        .onDisappear {
            resolveTask?.cancel()
            resolveTask = nil
        }
    }

    private func row(_ s: NuvioStream) -> some View {
        let playable = nuvio.canPlay(s)
        return CardButton(action: { play(s) }) {
            HStack(alignment: .top, spacing: 14) {
                if resolving == s.id {
                    ProgressView().frame(width: 30)
                } else {
                    Image(systemName: playable ? "play.circle.fill" : "nosign")
                        .font(.title2)
                        .foregroundStyle(playable ? Color.accentColor : .secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(s.headline).font(.callout.weight(.semibold)).lineLimit(2)
                    if let d = s.detail { Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(5) }
                    if s.isTorrent {
                        Text(nuvio.debrid.isConfigured
                             ? "Torrent · via \(nuvio.debrid.provider?.label ?? "debrid")"
                             : "Torrent — set up debrid under Addons to play it")
                            .font(.caption2).foregroundStyle(nuvio.debrid.isConfigured ? Color.secondary : Color.orange)
                    } else if !s.isPlayable {
                        Text("Opens outside the app").font(.caption2).foregroundStyle(.orange)
                    }
                    if let failure, failure.id == s.id {
                        Text(failure.text).font(.caption2).foregroundStyle(.red)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
        .disabled(!playable || resolving != nil)
    }

    private func play(_ s: NuvioStream) {
        resolveTask?.cancel()
        failure = nil
        resolving = s.id
        resolveTask = Task {
            defer { if resolving == s.id { resolving = nil } }
            do {
                let item = try await nuvio.prepareItem(meta: meta, video: video, stream: s)
                guard !Task.isCancelled else { return }
                library.play(item)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                failure = (s.id, error.localizedDescription)
            }
        }
    }
}

/// Install, order and remove addons.
struct NuvioAddonsView: View {
    @EnvironmentObject private var nuvio: NuvioClient
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var installing = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…/manifest.json", text: $link)
                        #if !os(tvOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    Button(installing ? "Installing…" : "Install addon") { install(link) }
                        .disabled(installing || link.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                } header: {
                    Text("Add an addon")
                } footer: {
                    Text("Paste an addon's link: in Nuvio it's under Settings → Addons; AIOStreams, Torrentio and other configurable addons show it on their configure page (the stremio:// install link works too). Torrent streams need a debrid service: Bass Player plays direct links.")
                }
                DebridSection(debrid: nuvio.debrid)
                Section("Installed") {
                    ForEach(nuvio.addons) { a in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(a.name).font(.headline)
                                Text(([a.version.map { "v\($0)" }] + [a.resources.map(\.name).joined(separator: ", ")]).compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) { nuvio.remove(a) } label: { Image(systemName: "trash") }
                        }
                    }
                    .onMove { nuvio.move(from: $0, to: $1) }
                    if !nuvio.addons.contains(where: { $0.manifestURL == NuvioClient.cinemeta }) {
                        Button("Add Cinemeta (titles and search)") { install(NuvioClient.cinemeta.absoluteString) }
                    }
                }
            }
            .navigationTitle("Addons")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func install(_ s: String) {
        installing = true
        error = nil
        Task {
            do {
                try await nuvio.install(s)
                link = ""
            } catch {
                self.error = error.localizedDescription
            }
            installing = false
        }
    }
}

/// Debrid service and API key (Keychain), with a key check.
private struct DebridSection: View {
    @ObservedObject var debrid: DebridSettings
    @State private var key = ""

    var body: some View {
        Section {
            Picker("Service", selection: $debrid.provider) {
                Text("None").tag(DebridProvider?.none)
                ForEach(DebridProvider.allCases) { Text($0.label).tag(DebridProvider?.some($0)) }
            }
            if let provider = debrid.provider {
                SecureField("\(provider.label) API key", text: $key)
                    #if !os(tvOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                HStack {
                    Button("Save and check") {
                        debrid.setKey(key)
                        Task { await debrid.check() }
                    }
                    .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
                    if !debrid.apiKey.isEmpty, key.isEmpty {
                        Text("Key saved").foregroundStyle(.secondary)
                    }
                    if let status = debrid.status {
                        Text(status).foregroundStyle(status == "Key works" ? Color.green : Color.secondary)
                    }
                }
                if !debrid.apiKey.isEmpty {
                    Button("Remove key", role: .destructive) { debrid.setKey(""); key = "" }
                }
            }
        } header: {
            Text("Debrid")
        } footer: {
            Text(debrid.provider.map { "Your API key is on \($0.keyPage). It stays in this device's Keychain. Torrent streams are sent to \($0.label), which returns a direct link if it already has the file cached; nothing is downloaded or shared from the headset." }
                 ?? "Plays the torrent results your addons return, through Real-Debrid, TorBox or Premiumize: they hand back a direct link, so nothing is downloaded or shared from the headset.")
        }
        .onChange(of: debrid.provider) { _, _ in key = "" }
    }
}
