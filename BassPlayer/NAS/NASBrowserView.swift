import SwiftUI

/// Shares → folders → files. Selecting a video file hands a `MediaItem` to the player.
struct NASBrowserView: View {
    @EnvironmentObject private var nas: NASClient
    @State private var showAdd = false

    private var validPinnedFolders: [(folder: PinnedNASFolder, share: NASShare)] {
        nas.pinnedFolders.compactMap { folder in
            guard let share = nas.shares.first(where: { $0.id == folder.shareID }) else { return nil }
            return (folder, share)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if nas.shares.isEmpty {
                    ContentUnavailableView {
                        Label("No shares yet", systemImage: "externaldrive.badge.plus")
                    } description: {
                        Text("Add your NAS (SMB or WebDAV) to browse and play files directly. Enter just the host to see all its shares.")
                    } actions: {
                        Button { showAdd = true } label: { Label("Add share", systemImage: "plus") }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    List {
                        if !validPinnedFolders.isEmpty {
                            Section("Pinned Folders") {
                                ForEach(validPinnedFolders, id: \.folder.id) { pair in
                                    NavigationLink(value: NASLocation(share: pair.share, path: pair.folder.path)) {
                                        Label {
                                            VStack(alignment: .leading) {
                                                Text(pair.folder.title).font(.headline)
                                                Text(pair.folder.path.isEmpty ? pair.folder.shareName : "\(pair.folder.shareName) · \(pair.folder.path)")
                                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        } icon: {
                                            Image(systemName: "pin.fill")
                                                .foregroundStyle(.orange)
                                        }
                                    }
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            nas.unpinFolder(pair.folder)
                                        } label: {
                                            Label("Unpin folder", systemImage: "pin.slash")
                                        }
                                    }
                                }
                                .onDelete { idx in
                                    idx.map { validPinnedFolders[$0].folder }.forEach { nas.unpinFolder($0) }
                                }
                            }
                        }
                        if validPinnedFolders.isEmpty {
                            sharesRows
                        } else {
                            Section("Shares") {
                                sharesRows
                            }
                        }
                    }
                }
            }
            .navigationTitle("NAS")
            .navigationDestination(for: NASLocation.self) { loc in
                NASFolderView(location: loc)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showAdd = true } label: { Label("Add share", systemImage: "plus") }
                }
            }
            .sheet(isPresented: $showAdd) { NASShareEditor() }
        }
    }

    private var sharesRows: some View {
        ForEach(nas.shares) { share in
            NavigationLink(value: NASLocation(share: share, path: "")) {
                Label {
                    VStack(alignment: .leading) {
                        Text(share.name).font(.headline)
                        Text("\(share.kind.label) · \(share.address)").font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "externaldrive.connected.to.line.below")
                }
            }
        }
        .onDelete { idx in idx.map { nas.shares[$0] }.forEach { nas.remove($0) } }
    }
}

struct NASLocation: Hashable {
    let share: NASShare
    let path: String
}

struct NASFolderView: View {
    let location: NASLocation
    @EnvironmentObject private var nas: NASClient
    @EnvironmentObject private var library: LibraryStore
    @State private var entries: [NASEntry] = []
    @State private var loading = true
    @State private var error: String?
    @State private var sort: FolderSort = .name

    enum FolderSort: String, CaseIterable, Identifiable {
        case name = "Name", date = "Date", size = "Size"
        var id: String { rawValue }
    }

    private var visibleEntries: [NASEntry] {
        let filtered = entries.filter { $0.isDirectory || $0.isVideo }
        let dirs = filtered.filter(\.isDirectory).sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let videos = filtered.filter { !$0.isDirectory }.sorted { a, b in
            switch sort {
            case .name:
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .date:
                let da = a.modifiedDate ?? .distantPast
                let db = b.modifiedDate ?? .distantPast
                if da != db { return da > db }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            case .size:
                if a.size != b.size { return a.size > b.size }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
        return dirs + videos
    }

    private var isPinned: Bool {
        nas.isPinned(share: location.share, path: location.path)
    }

    var body: some View {
        Group {
            if loading {
                ProgressView("Listing…")
            } else if let error {
                ContentUnavailableView("Can't open folder", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if visibleEntries.isEmpty {
                ContentUnavailableView("Empty", systemImage: "folder")
            } else {
                List {
                    ForEach(visibleEntries) { e in
                        if e.isDirectory {
                            NavigationLink(value: NASLocation(share: location.share, path: e.path)) {
                                Label(e.name, systemImage: "folder")
                            }
                        } else {
                            videoRow(e)
                        }
                    }
                }
            }
        }
        .navigationTitle(location.path.isEmpty ? location.share.name : (location.path as NSString).lastPathComponent)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    if isPinned {
                        nas.unpinFolder(share: location.share, path: location.path)
                    } else {
                        nas.pinFolder(share: location.share, path: location.path)
                    }
                } label: {
                    Label(isPinned ? "Unpin folder" : "Pin folder", systemImage: isPinned ? "pin.fill" : "pin")
                }

                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(FolderSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
            }
        }
        .task(id: location) { await load() }
        .refreshable { await Task { await load() }.value }
    }

    private func videoRow(_ e: NASEntry) -> some View {
        let probe = nas.mediaItem(share: location.share, entry: e)
        let progress = library.progress(for: probe)
        let watched = progress == nil && library.isWatchedLocally(probe)
        let hasSidecar = !nas.sidecarSubtitles(for: e, in: entries, share: location.share).isEmpty

        return Button {
            playVideo(e)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Label(e.name, systemImage: "film")
                        .lineLimit(2)
                    Spacer()
                    if hasSidecar {
                        Image(systemName: "captions.bubble")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if watched {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    }
                    if let d = e.modifiedDate {
                        Text(d, style: .date)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if e.size > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let progress, progress > 0.01 {
                    ProgressView(value: progress)
                        .tint(.accentColor)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func playVideo(_ entry: NASEntry) {
        let sortedVideos = visibleEntries.filter { !$0.isDirectory }
        let queue = sortedVideos.map { nas.mediaItem(share: location.share, entry: $0, folderEntries: entries) }
        library.registerNASFolder(queue)
        if let picked = queue.first(where: { $0.id == "nas:\(location.share.id.uuidString):\(entry.path)" }) {
            library.play(picked)
        } else {
            library.play(nas.mediaItem(share: location.share, entry: entry, folderEntries: entries))
        }
    }

    private func load() async {
        loading = true; error = nil
        do {
            let found = try await nas.list(share: location.share, path: location.path)
            if Task.isCancelled { return }      // another folder, or the page is gone
            entries = found
        } catch {
            if Task.isCancelled || error.isCancellation { return }
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct NASShareEditor: View {
    @EnvironmentObject private var nas: NASClient
    @Environment(\.dismiss) private var dismiss
    @State private var share = NASShare(name: "", kind: .smb, address: "", username: "")
    @State private var password = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Share") {
                    TextField("Name (e.g. Synology)", text: $share.name)
                        .accessibilityIdentifier("nasName")
                    Picker("Type", selection: $share.kind) {
                        ForEach(NASShare.Kind.allCases) { Text($0.label).tag($0) }
                    }
                    TextField(share.kind == .smb ? "nas.local/video  or  192.168.1.20" : "https://nas.local:5006/video", text: $share.address)
                        .accessibilityIdentifier("nasAddress")
                        .textInputAutocapitalization(.never)
                    if share.kind == .smb {
                        Text("Host alone lists the shares; host/share opens one share directly.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Sign in") {
                    TextField("Username (blank for guest)", text: $share.username)
                        .textInputAutocapitalization(.never)
                    SecureField("Password", text: $password)
                    if share.kind == .smb {
                        TextField("Domain / workgroup (optional)", text: $share.domain)
                            .textInputAutocapitalization(.never)
                    }
                }
            }
            .navigationTitle("Add NAS share")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if share.name.isEmpty { share.name = share.address }
                        nas.add(share, password: password)
                        dismiss()
                    }
                    .disabled(share.address.isEmpty)
                }
            }
        }
    }
}
