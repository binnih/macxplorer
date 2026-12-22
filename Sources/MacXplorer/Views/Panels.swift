import SwiftUI
import AppKit

// MARK: - Properties

struct PropertiesView: View {
    let urls: [URL]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                GeneralPane(urls: urls)
                    .tabItem { Text("General") }
                if urls.count == 1 {
                    PermissionsPane(url: urls[0])
                        .tabItem { Text("Permissions") }
                }
            }
            .padding([.horizontal, .top])
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 540)
    }
}

struct GeneralPane: View {
    let urls: [URL]
    @State private var sizeText = "Calculating…"
    @State private var info: Info?

    /// Everything shown that reads the disk. Loaded once, off the main thread: `body` runs on every redraw,
    /// and on a busy network share each lookup can stall.
    private struct Info: Sendable {
        var items: [FileItem]
        var linkTarget: String?
        var accessed: Date?
        var opensWith: String?
        var volume: String?
        var free: Int64?
    }

    var body: some View {
        let items = info?.items ?? []
        let single = urls.count == 1
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    if single, let f = items.first {
                        IconView(item: f, size: 64, thumbnails: true)
                    } else if single {
                        Color.clear.frame(width: 64, height: 64)
                    } else {
                        Image(systemName: "doc.on.doc").font(.system(size: 44)).frame(width: 64, height: 64)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(single ? urls[0].lastPathComponent : "\(info == nil ? urls.count : items.count) items")
                            .font(.title3.weight(.semibold))
                            .textSelection(.enabled)
                        Text(single ? (items.first?.kind ?? " ") : "Multiple items")
                            .foregroundStyle(.secondary)
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 9) {
                    row("Size", sizeText)
                    if single, let info, let f = info.items.first {
                        if let t = f.contentType { row("Type", "\(f.kind) (\(t.identifier))") }
                        row("Location", (f.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                        if let dest = info.linkTarget { row("Link Target", dest) }
                        Divider().gridCellColumns(2)
                        row("Created", Fmt.longDate(f.created))
                        row("Modified", Fmt.longDate(f.modified))
                        row("Accessed", Fmt.longDate(info.accessed))
                        if let app = info.opensWith {
                            Divider().gridCellColumns(2)
                            row("Opens With", app)
                        }
                        if let volume = info.volume {
                            Divider().gridCellColumns(2)
                            row("Volume", volume)
                            if let free = info.free { row("Free Space", Fmt.bytes(free)) }
                        }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            let list = urls
            info = await Task.detached(priority: .userInitiated) { Self.load(list) }.value
            // Closing the window stops the count: a whole disk can take minutes.
            let result = await inBackground { () -> (Int64, Int, Int) in
                var bytes: Int64 = 0, files = 0, dirs = 0
                for u in list {
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
                    if isDir.boolValue {
                        dirs += 1
                        let s = Loader.folderStats(u, isCancelled: { Task.isCancelled })
                        bytes += s.bytes
                        files += s.items
                    } else {
                        files += 1
                        bytes += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                    }
                }
                return (bytes, files, dirs)
            }
            let (bytes, count, dirs) = result
            if dirs > 0 {
                sizeText = "\(count) item\(count == 1 ? "" : "s"), totalling \(Fmt.bytes(bytes))"
            } else {
                sizeText = "\(Fmt.bytes(bytes)) (\(bytes.formatted()) bytes)"
            }
        }
    }

    private nonisolated static func load(_ urls: [URL]) -> Info {
        var i = Info(items: urls.compactMap { FileItem(url: $0) })
        guard urls.count == 1, let f = i.items.first else { return i }
        if f.isSymlink { i.linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: f.url.path) }
        i.accessed = (try? f.url.resourceValues(forKeys: [.contentAccessDateKey]))?.contentAccessDate
        if !f.isDirectory, let app = NSWorkspace.shared.urlForApplication(toOpen: f.url) {
            i.opensWith = FileManager.default.displayName(atPath: app.path)
        }
        if let v = try? f.url.resourceValues(forKeys: [.volumeLocalizedNameKey, .volumeAvailableCapacityForImportantUsageKey]) {
            i.volume = v.volumeLocalizedName ?? "—"
            i.free = v.volumeAvailableCapacityForImportantUsage
        }
        return i
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).lineLimit(3)
        }
    }
}

struct PermissionsPane: View {
    let url: URL
    @State private var perms = 0
    /// Until the real permissions are known, a change would start from none and take away read and write access.
    @State private var loaded = false
    @State private var owner = "—"
    @State private var group = "—"
    @State private var isDir = false
    @State private var error: String?
    /// For a symlink: the item it points to. Its permissions are shown, read-only, because changing
    /// permissions through a link changes the original item, not the link.
    @State private var linkTarget: URL?
    /// A change is being written: the next one waits, so it starts from the permissions that change left.
    @State private var applying = false

    private var fileOptions: [(Int, String)] { [(0, "None"), (4, "Read-only"), (6, "Read and write")] }
    private var dirOptions: [(Int, String)] {
        [(0, "None"), (4, "List files only"), (5, "Access files"), (7, "Create and delete files")]
    }

    var body: some View {
        Form {
            if let linkTarget {
                Section {
                    Text("This is a link. These are the permissions of the original item, “\(linkTarget.path)”. To change them, open the original’s Properties.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Owner — \(owner)") {
                accessPicker(shift: 6)
            }
            Section("Group — \(group)") {
                accessPicker(shift: 3)
            }
            Section("Others") {
                accessPicker(shift: 0)
            }
            if !isDir {
                Section("Execute") {
                    Toggle("Allow executing file as program", isOn: Binding(
                        get: { perms & 0o100 != 0 },
                        set: { apply($0 ? perms | 0o111 : perms & ~0o111) }))
                }
            }
            Section {
                LabeledContent("Mode", value: "\(String(perms, radix: 8)) (\(symbolic))")
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .disabled(!loaded || linkTarget != nil || applying)
        .task { await load() }
    }

    private var symbolic: String {
        let chars = Array("rwxrwxrwx")
        return String((0..<9).map { i in perms & (1 << (8 - i)) != 0 ? chars[i] : "-" })
    }

    private func accessPicker(shift: Int) -> some View {
        let opts = isDir ? dirOptions : fileOptions
        let mask = isDir ? 7 : 6
        return Picker("Access", selection: Binding(
            get: { (perms >> shift) & mask },
            set: { v in
                var p = perms & ~(mask << shift)
                p |= v << shift
                apply(p)
            })) {
            ForEach(opts, id: \.0) { Text($0.1).tag($0.0) }
        }
    }

    // Reading and changing permissions happen off the main thread: on a network share each call waits on the
    // server, and one that stopped answering would freeze the window.

    private func load() async {
        let url = self.url
        let (target, info) = await inBackground { () -> (URL?, (perms: Int, owner: String?, group: String?, isDir: Bool)?) in
            let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil ? url.resolvingSymlinksInPath() : nil
            guard let a = try? FileManager.default.attributesOfItem(atPath: (target ?? url).path) else { return (target, nil) }
            return (target, ((a[.posixPermissions] as? Int) ?? 0, a[.ownerAccountName] as? String, a[.groupOwnerAccountName] as? String,
                             (a[.type] as? FileAttributeType) == .typeDirectory))
        }
        linkTarget = target
        guard let info else {
            error = target != nil ? "The original item can’t be found." : "The permissions can’t be read."
            return
        }
        perms = info.perms
        owner = info.owner ?? "—"
        group = info.group ?? "—"
        isDir = info.isDir
        loaded = true
    }

    private func apply(_ p: Int) {
        guard linkTarget == nil else { return }   // never change permissions through a link
        let path = url.path
        applying = true
        Task {
            let failure = await inBackground { () -> String? in
                do { try FileManager.default.setAttributes([.posixPermissions: p], ofItemAtPath: path) }
                catch { return error.localizedDescription }
                return nil
            }
            if let failure { error = failure } else { perms = p; error = nil }
            applying = false
        }
    }
}

// MARK: - Keyboard shortcuts

struct ShortcutsView: View {
    @Environment(\.dismiss) private var dismiss

    private let sections: [(String, [(String, String)])] = [
        ("General", [
            ("⌘N", "New window"), ("⌘T", "New tab"), ("⌘W", "Close tab"),
            ("⌃Tab / ⌃⇧Tab", "Next / previous tab"), ("⌥1 … ⌥9", "Go to tab"),
            ("⌘?", "Show keyboard shortcuts"), ("⌘,", "Preferences"),
        ]),
        ("Navigation", [
            ("⌥← / ⌘[", "Back"), ("⌥→ / ⌘]", "Forward"), ("⌥↑ / ⌘↑", "Parent folder"),
            ("⌥↓ / ⌘↓ / Return", "Open item"), ("⌥Home / ⇧⌘H", "Home folder"),
            ("⌘L / ⌃L", "Enter location"), ("⌘F, or just type", "Search"),
            ("Backspace", "Back"), ("⌘D", "Bookmark this location"),
        ]),
        ("View", [
            ("⌘1 / ⌘2", "List / grid view"), ("⌃H / ⇧⌘.", "Show hidden files"),
            ("⌘= / ⌘- / ⌘0", "Zoom in / out / reset"), ("⌘R", "Reload"),
            ("⌃⌘S", "Toggle sidebar"), ("Space", "Quick Look preview"),
        ]),
        ("Editing", [
            ("⌘X / ⌘C / ⌘V", "Cut / copy / paste"), ("⌘A / ⇧⌘I", "Select all / invert"),
            ("F2", "Rename"), ("⇧⌘N", "New folder"), ("Delete / ⌘⌫", "Move to trash"),
            ("⇧Delete / ⌥⌘⌫", "Delete permanently"), ("⌘Z / ⇧⌘Z", "Undo / redo"),
            ("⌘I", "Properties"), ("⌥⌘C", "Copy location"), ("⌥ while dropping", "Force copy"),
        ]),
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(sections, id: \.0) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(section.0).font(.headline)
                            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                                ForEach(section.1, id: \.0) { k in
                                    GridRow {
                                        Text(k.0)
                                            .font(.system(.body, design: .rounded).weight(.medium))
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.07)))
                                            .gridColumnAlignment(.trailing)
                                        Text(k.1)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
                .padding(12)
        }
        .frame(width: 520, height: 600)
    }
}

// MARK: - Preferences

struct PreferencesView: View {
    @Bindable private var lib = Library.shared

    var body: some View {
        Form {
            Section("General") {
                Toggle("Sort folders before files", isOn: $lib.foldersFirst)
                Toggle("Show hidden files", isOn: $lib.showHidden)
                Picker("Default view", selection: $lib.defaultViewMode) {
                    Text("Grid").tag(ViewMode.grid)
                    Text("List").tag(ViewMode.list)
                }
            }
            Section("Performance") {
                Toggle("Show thumbnails", isOn: $lib.showThumbnails)
                Toggle("Count number of items in folders", isOn: $lib.countFolderItems)
            }
            Section("Context Menu") {
                Toggle("Show “Delete Permanently”", isOn: $lib.showDeletePermanently)
                Toggle("Show “Make Link”", isOn: $lib.showMakeLink)
            }
            Section {
                Text("Templates: put files in ~/Templates to have them appear under “New Document”.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
