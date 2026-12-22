import SwiftUI
import UniformTypeIdentifiers
import AppKit

struct SidebarView: View {
    let model: WindowModel
    let tab: TabModel

    private struct Place { let loc: Location; let title: String; let icon: String }

    private var places: [Place] {
        [
            Place(loc: .recent, title: "Recent", icon: "clock"),
            Place(loc: .starred, title: "Starred", icon: "star"),
            Place(loc: .home, title: "Home", icon: "house"),
            Place(loc: .place("Desktop"), title: "Desktop", icon: "menubar.dock.rectangle"),
            Place(loc: .place("Documents"), title: "Documents", icon: "doc"),
            Place(loc: .place("Downloads"), title: "Downloads", icon: "arrow.down.circle"),
            Place(loc: .place("Music"), title: "Music", icon: "music.note"),
            Place(loc: .place("Pictures"), title: "Pictures", icon: "photo"),
            Place(loc: .place("Movies"), title: "Videos", icon: "film"),
            Place(loc: .trash, title: "Trash", icon: "trash"),
        ]
    }

    var body: some View {
        let lib = Library.shared
        let selection = Binding<Location?>(
            get: { tab.location },
            set: { if let l = $0, l != tab.location { tab.go(to: l) } }
        )
        List(selection: selection) {
            Section {
                ForEach(places, id: \.title) { p in
                    SidebarRow(loc: p.loc, title: p.title, icon: p.icon, model: model, tab: tab)
                        .tag(p.loc)
                }
            }

            if !lib.bookmarks.isEmpty {
                Section("Bookmarks") {
                    ForEach(lib.bookmarks, id: \.self) { path in
                        let url = URL(fileURLWithPath: path, isDirectory: true)   // without isDirectory, it asks the disk
                        SidebarRow(loc: .folder(url), title: url.lastPathComponent, icon: "bookmark",
                                   model: model, tab: tab, bookmark: path)
                            .tag(Location.folder(url))
                    }
                    .onMove { lib.bookmarks.move(fromOffsets: $0, toOffset: $1) }
                }
            }

            Section("Locations") {
                ForEach(Volumes.shared.list.filter { !$0.isRoot }) { v in
                    SidebarRow(loc: .folder(v.url), title: v.name, icon: "externaldrive",
                               model: model, tab: tab, volume: v)
                        .tag(Location.folder(v.url))
                }
                SidebarRow(loc: .otherLocations, title: "Other Locations", icon: "plus", model: model, tab: tab)
                    .tag(Location.otherLocations)
            }
        }
        .listStyle(.sidebar)
    }
}

struct SidebarRow: View {
    let loc: Location
    let title: String
    let icon: String
    let model: WindowModel
    let tab: TabModel
    var bookmark: String? = nil
    var volume: Volumes.Volume? = nil
    @State private var dropTarget = false

    var body: some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer(minLength: 0)
            if let v = volume, v.ejectable {
                Button { Volumes.shared.eject(v) } label: { Image(systemName: "eject.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Eject “\(v.name)”")
            }
        }
        .padding(.vertical, 1)
        .background {
            if dropTarget { RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.25)) }
        }
        .contextMenu {
            if let url = loc.folderURL {
                Button("Open in New Tab") { model.newTab(loc, activate: false) }
                Button("Open in New Window") { model.openWindowHandler?(url) }
                Divider()
                if loc.isTrash {
                    Button("Empty Trash…") { model.emptyTrashPrompt = true }
                    Divider()
                }
                if let bookmark {
                    Button("Remove from Bookmarks") { Library.shared.bookmarks.removeAll { $0 == bookmark } }
                } else if !loc.isTrash {
                    Button(Library.shared.isBookmarked(url) ? "Remove from Bookmarks" : "Add to Bookmarks") {
                        Library.shared.toggleBookmark(url)
                    }
                }
                if let v = volume, v.ejectable {
                    Button("Eject") { Volumes.shared.eject(v) }
                }
                Divider()
                Button("Properties") { model.showProperties([url]) }
            } else {
                Button("Open in New Tab") { model.newTab(loc, activate: false) }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            guard let url = loc.folderURL else { return false }
            return tab.handleDrop(providers, into: url)
        }
    }
}

// MARK: - Other Locations

struct OtherLocationsView: View {
    let tab: TabModel
    @State private var server = ""

    var body: some View {
        VStack(spacing: 0) {
            List {
                Section("On This Computer") {
                    ForEach(Volumes.shared.list) { v in
                        Button { tab.go(to: .folder(v.url)) } label: { VolumeRow(volume: v) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Open in New Tab") { tab.window?.newTab(.folder(v.url), activate: false) }
                                Button("Properties") { tab.window?.showProperties([v.url]) }
                                if v.ejectable { Button("Eject") { Volumes.shared.eject(v) } }
                            }
                    }
                }
                Section("Networks") {
                    Text("Use “Connect to Server” below to mount SMB, AFP, NFS, FTP or WebDAV shares. Connected servers appear in the sidebar.")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
            }
            .listStyle(.inset)
            Divider()
            HStack(spacing: 10) {
                Text("Connect to Server").font(.headline)
                TextField("Enter server address… (e.g. smb://nas.local/share)", text: $server)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(connect)
                Button("Connect", action: connect)
                    .disabled(server.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(10)
            .background(.bar)
        }
    }

    private func connect() {
        var s = server.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return }
        if !s.contains("://") { s = "smb://" + s }
        if let u = URL(string: s) { NSWorkspace.shared.open(u) }
    }
}

struct VolumeRow: View {
    let volume: Volumes.Volume

    var body: some View {
        HStack(spacing: 12) {
            FileIcon(url: volume.url, fallback: .volume)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 3) {
                Text(volume.isRoot ? "\(volume.name) (Computer)" : volume.name).font(.body.weight(.medium))
                if volume.total > 0 {
                    ProgressView(value: Double(volume.total - volume.available), total: Double(volume.total))
                        .frame(maxWidth: 220)
                        .controlSize(.small)
                }
            }
            Spacer()
            if volume.total > 0 {
                Text("\(Fmt.bytes(volume.available)) / \(Fmt.bytes(volume.total)) available")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Text(volume.url.path).foregroundStyle(.tertiary).lineLimit(1)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}
