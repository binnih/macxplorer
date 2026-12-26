import Foundation
import AppKit
import NetFS
import Observation
import os
import Quartz
import QuickLookThumbnailing
import UniformTypeIdentifiers

extension Notification.Name {
    static let macxplorerLibraryChanged = Notification.Name("MacXplorerLibraryChanged")
}

// MARK: - Preferences, starred files and bookmarks

@MainActor @Observable
final class Library {
    static let shared = Library()

    var starred: Set<String> { didSet { save(Array(starred), "starred"); changed(reloadStarred: true) } }
    var bookmarks: [String] { didSet { save(bookmarks, "bookmarks") } }
    var showHidden: Bool { didSet { save(showHidden, "showHidden"); changed() } }
    var foldersFirst: Bool { didSet { save(foldersFirst, "foldersFirst"); changed() } }
    var showThumbnails: Bool { didSet { save(showThumbnails, "showThumbnails") } }
    var countFolderItems: Bool { didSet { save(countFolderItems, "countFolderItems"); changed(reload: true) } }
    var showDeletePermanently: Bool { didSet { save(showDeletePermanently, "showDeletePermanently") } }
    var showMakeLink: Bool { didSet { save(showMakeLink, "showMakeLink") } }
    var defaultViewMode: ViewMode { didSet { save(defaultViewMode.rawValue, "viewMode") } }
    var gridZoom: Int { didSet { save(gridZoom, "gridZoom") } }
    var listZoom: Int { didSet { save(listZoom, "listZoom") } }
    /// The last sort chosen anywhere: used for folders that have no sort of their own yet.
    private(set) var sortKey: SortKey { didSet { save(sortKey.rawValue, "sortKey") } }
    private(set) var sortAscending: Bool { didSet { save(sortAscending, "sortAscending") } }
    /// Sort chosen per folder (or per place, such as Recent), as "key|asc" or "key|desc".
    @ObservationIgnored private var folderSorts: [String: String] { didSet { save(folderSorts, "folderSorts") } }
    /// List view column widths per folder (encoded table column customization), and the last one set.
    @ObservationIgnored private var folderColumns: [String: Data] { didSet { save(folderColumns, "folderColumns") } }
    @ObservationIgnored private var lastColumns: Data? { didSet { if let lastColumns { save(lastColumns, "lastColumns") } } }

    static let gridSizes: [CGFloat] = [48, 64, 96, 128, 192]
    static let listSizes: [CGFloat] = [16, 24, 32]
    var gridIconSize: CGFloat { Self.gridSizes[min(max(gridZoom, 0), Self.gridSizes.count - 1)] }
    var listIconSize: CGFloat { Self.listSizes[min(max(listZoom, 0), Self.listSizes.count - 1)] }

    private init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            "foldersFirst": true, "showThumbnails": true, "countFolderItems": true,
            "gridZoom": 1, "listZoom": 0, "viewMode": "grid",
            "showDeletePermanently": true, "showMakeLink": false, "showHidden": false,
            "sortKey": "name", "sortAscending": true,
        ])
        starred = Set(d.stringArray(forKey: "starred") ?? [])
        bookmarks = d.stringArray(forKey: "bookmarks") ?? []
        showHidden = d.bool(forKey: "showHidden")
        foldersFirst = d.bool(forKey: "foldersFirst")
        showThumbnails = d.bool(forKey: "showThumbnails")
        countFolderItems = d.bool(forKey: "countFolderItems")
        showDeletePermanently = d.bool(forKey: "showDeletePermanently")
        showMakeLink = d.bool(forKey: "showMakeLink")
        defaultViewMode = ViewMode(rawValue: d.string(forKey: "viewMode") ?? "grid") ?? .grid
        gridZoom = d.integer(forKey: "gridZoom")
        listZoom = d.integer(forKey: "listZoom")
        sortKey = SortKey(rawValue: d.string(forKey: "sortKey") ?? "name") ?? .name
        sortAscending = d.bool(forKey: "sortAscending")
        folderSorts = (d.dictionary(forKey: "folderSorts") as? [String: String]) ?? [:]
        folderColumns = (d.dictionary(forKey: "folderColumns") as? [String: Data]) ?? [:]
        lastColumns = d.data(forKey: "lastColumns")
    }

    /// Column layout for a place: its own, otherwise the last one set anywhere.
    func columns(for place: String) -> Data? { folderColumns[place] ?? lastColumns }

    func rememberColumns(_ data: Data, for place: String) {
        guard folderColumns[place] != data else { return }
        lastColumns = data
        var all = folderColumns
        all[place] = data
        folderColumns = Self.pruned(all)
    }

    /// The sort for a place: its own if one was chosen there, otherwise the last one chosen.
    func sort(for place: String) -> (SortKey, Bool) {
        if let v = folderSorts[place] {
            let parts = v.split(separator: "|")
            if parts.count == 2, let key = SortKey(rawValue: String(parts[0])) { return (key, parts[1] == "asc") }
        }
        return (sortKey, sortAscending)
    }

    /// Whether a sort was ever chosen for this place itself.
    func hasOwnSort(for place: String) -> Bool { folderSorts[place] != nil }

    func rememberSort(_ key: SortKey, ascending: Bool, for place: String) {
        sortKey = key
        sortAscending = ascending
        var all = folderSorts
        all[place] = "\(key.rawValue)|\(ascending ? "asc" : "desc")"
        folderSorts = Self.pruned(all)
    }

    /// Past 2000 entries, forget local folders that no longer exist. Folders on other drives are kept
    /// (the drive may just be unplugged), and checking them could block on a slow share.
    private static func pruned<V>(_ all: [String: V]) -> [String: V] {
        guard all.count > 2000 else { return all }
        return all.filter { !$0.key.hasPrefix("/") || IconCache.isSlowPath($0.key) || FileManager.default.fileExists(atPath: $0.key) }
    }

    private func save(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: key) }
    /// `reload` re-lists every tab; `reloadStarred` only tabs showing Starred.
    private func changed(reload: Bool = false, reloadStarred: Bool = false) {
        NotificationCenter.default.post(name: .macxplorerLibraryChanged, object: nil,
                                        userInfo: ["reload": reload, "reloadStarred": reloadStarred])
    }

    func isStarred(_ url: URL) -> Bool { starred.contains(url.path) }

    func toggleStar(_ urls: [URL]) {
        let paths = urls.map(\.path)
        if paths.allSatisfy(starred.contains) { starred.subtract(paths) } else { starred.formUnion(paths) }
    }

    func isBookmarked(_ url: URL) -> Bool { bookmarks.contains(url.path) }

    func toggleBookmark(_ url: URL) {
        if let i = bookmarks.firstIndex(of: url.path) { bookmarks.remove(at: i) } else { bookmarks.append(url.path) }
    }

    /// Keep starred/bookmarked paths valid after a rename or move, including items inside a moved folder.
    func itemMoved(from: URL, to: URL) {
        let prefix = from.path + "/"
        func moved(_ p: String) -> String {
            if p == from.path { return to.path }
            return p.hasPrefix(prefix) ? to.path + "/" + p.dropFirst(prefix.count) : p
        }
        let s = Set(starred.map(moved))
        if s != starred { starred = s }
        let b = bookmarks.map(moved)
        if b != bookmarks { bookmarks = b }
        // Targets are under `to` and sources under `from`, so a renamed key never lands on another one being renamed.
        func rekeyed<V>(_ d: [String: V]) -> [String: V] {
            var out = d
            for (k, v) in d where moved(k) != k { out[k] = nil; out[moved(k)] = v }
            return out
        }
        if folderSorts.keys.contains(where: { moved($0) != $0 }) { folderSorts = rekeyed(folderSorts) }
        if folderColumns.keys.contains(where: { moved($0) != $0 }) { folderColumns = rekeyed(folderColumns) }
    }
}

// MARK: - Mounted volumes

@MainActor @Observable
final class Volumes {
    static let shared = Volumes()

    struct Volume: Identifiable, Hashable {
        let url: URL
        let name: String
        let isRoot: Bool
        let ejectable: Bool
        let total: Int64
        let available: Int64
        var id: String { url.path }
    }

    private(set) var list: [Volume] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        refresh()
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    @ObservationIgnored private var generation = 0

    /// Off the main thread: a network share that stopped answering can block the size lookup until it times out.
    func refresh() {
        generation += 1
        let gen = generation
        Task {
            let list = await Task.detached(priority: .userInitiated) { Self.load() }.value
            if gen == generation { self.list = list }   // a newer refresh may have finished first
        }
    }

    private nonisolated static func load() -> [Volume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeLocalizedNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey,
            .volumeIsInternalKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeIsBrowsableKey,
            .volumeURLForRemountingKey, .volumeUUIDStringKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var sources = UserDefaults.standard.dictionary(forKey: sourcesKey) as? [String: String] ?? [:]
        defer { UserDefaults.standard.set(sources, forKey: sourcesKey) }
        return urls.compactMap { u in
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.volumeIsBrowsable ?? true else { return nil }
            let isRoot = u.path == "/"
            // Remember how to mount it again, so bookmarks into it still work after it's unmounted.
            if !isRoot, let src = v.volumeURLForRemounting?.absoluteString ?? v.volumeUUIDString { sources[u.path] = src }
            let avail = max(v.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v.volumeAvailableCapacity ?? 0))
            let ejectable = !isRoot && ((v.volumeIsEjectable ?? false) || (v.volumeIsRemovable ?? false) || !(v.volumeIsInternal ?? true))
            return Volume(url: u, name: v.volumeLocalizedName ?? v.volumeName ?? u.lastPathComponent,
                          isRoot: isRoot, ejectable: ejectable,
                          total: Int64(v.volumeTotalCapacity ?? 0), available: avail)
        }
    }

    private nonisolated static let sourcesKey = "volumeMountSources"
    @ObservationIgnored private var mounting: Set<String> = []

    /// If `url` is inside a volume under /Volumes that isn't mounted, mounts it (asking for the server address if it
    /// was never seen mounted) and calls `done` with `url` on the new mount point. Returns false when there is nothing to mount.
    func mountIfNeeded(_ url: URL, done: @escaping (URL) -> Void) -> Bool {
        let parts = url.pathComponents   // ["/", "Volumes", name, ...]
        guard parts.count >= 3, parts[1] == "Volumes" else { return false }
        let mountPoint = "/Volumes/" + parts[2]
        // The list loads in the background, so also check the disk before deciding it's unmounted.
        guard !list.contains(where: { $0.url.path == mountPoint }),
              !FileManager.default.fileExists(atPath: mountPoint) else { return false }
        guard !mounting.contains(mountPoint) else { return true }   // a second click while the first mount runs
        guard let source = (UserDefaults.standard.dictionary(forKey: Self.sourcesKey) as? [String: String])?[mountPoint]
                ?? askServer(for: parts[2]) else { return true }
        mounting.insert(mountPoint)
        Task {
            let result = await Task.detached(priority: .userInitiated) { Self.mount(source, at: mountPoint) }.value
            mounting.remove(mountPoint)
            switch result {
            case .success(let path):
                done(parts.dropFirst(3).reduce(URL(fileURLWithPath: path, isDirectory: true)) { $0.appendingPathComponent($1) })
            case .failure(let message):
                let a = NSAlert()
                a.messageText = "Unable to mount “\(parts[2])”"
                a.informativeText = message.text
                a.runModal()
            }
        }
        return true
    }

    /// A volume we have never seen mounted: ask where it lives. Once mounted, `load()` remembers it.
    private func askServer(for name: String) -> String? {
        let a = NSAlert()
        a.messageText = "“\(name)” isn’t connected"
        a.informativeText = "Enter the server address to connect to it."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "smb://server/\(name)"
        a.accessoryView = field
        a.addButton(withTitle: "Connect")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        var s = field.stringValue.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return nil }
        if !s.contains("://") { s = "smb://" + s }
        return s
    }

    private struct MountError: Error { let text: String }

    /// Network shares go through NetFS (which asks for a password if the keychain has none); local disks through diskutil.
    private nonisolated static func mount(_ source: String, at mountPoint: String) -> Result<String, MountError> {
        if source.contains("://") {
            guard let u = URL(string: source) else { return .failure(MountError(text: "“\(source)” isn’t a valid server address.")) }
            var points: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(u as CFURL, nil, nil, nil, nil, nil, &points)
            let mounted = (points?.takeRetainedValue() as? [String])?.first
            if status == 0 || status == EEXIST { return .success(mounted ?? mountPoint) }
            if status == ECANCELED || status == -128 { return .failure(MountError(text: "The connection was cancelled.")) }
            return .failure(MountError(text: "Couldn’t connect to \(u.host ?? source) (error \(status)). The server may be offline or out of reach."))
        }
        let r = Shell.run("/usr/sbin/diskutil", ["mount", source])
        guard r.status == 0 else {
            return .failure(MountError(text: r.output.isEmpty ? "The disk isn’t connected." : r.output))
        }
        // The disk may come back under a different name; find it by its UUID.
        let keys: [URLResourceKey] = [.volumeUUIDStringKey]
        let found = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [])?
            .first { (try? $0.resourceValues(forKeys: Set(keys)))?.volumeUUIDString == source }
        return .success(found?.path ?? mountPoint)
    }

    func eject(_ v: Volume) {
        let url = v.url
        Task.detached {
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) }
            catch {
                let message = error.localizedDescription
                await MainActor.run {
                    let a = NSAlert()
                    a.messageText = "Unable to eject “\(v.name)”"
                    a.informativeText = message
                    a.runModal()
                }
            }
        }
    }
}

// MARK: - Clipboard (shared with Finder via the general pasteboard)

@MainActor @Observable
final class FileClipboard {
    static let shared = FileClipboard()
    private(set) var cutPaths: Set<String> = []
    @ObservationIgnored private var changeCount = -1

    func set(_ urls: [URL], cut: Bool) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls as [NSURL])
        changeCount = pb.changeCount
        cutPaths = cut ? Set(urls.map(\.path)) : []
    }

    func read() -> (urls: [URL], cut: Bool) {
        let pb = NSPasteboard.general
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let ours = pb.changeCount == changeCount
        if !ours { cutPaths = [] }
        return (urls, ours && !cutPaths.isEmpty)
    }

    var hasFiles: Bool {
        NSPasteboard.general.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    func clearCut() { cutPaths = [] }
    func isCut(_ url: URL) -> Bool { !cutPaths.isEmpty && cutPaths.contains(url.path) }

    func copyText(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        changeCount = pb.changeCount
        cutPaths = []
    }
}


// MARK: - Icons & thumbnails

@MainActor
final class IconCache {
    static let shared = IconCache()
    private let icons = NSCache<NSString, NSImage>()
    private let thumbs = NSCache<NSString, NSImage>()

    init() {
        icons.countLimit = 2000
        thumbs.countLimit = 600
    }

    private let typeIcons = NSCache<NSString, NSImage>()
    /// Reading a file's own icon touches the disk. On a network or external drive that can take
    /// seconds while a copy is using the connection, so those icons load on these threads instead.
    private nonisolated static let loader: OperationQueue = {
        let q = OperationQueue()
        q.name = "MacXplorer.icons"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    /// Folders that can be slow to answer: other volumes, network mounts and cloud storage.
    nonisolated static func isSlowPath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path.hasPrefix("/Network/") || path.hasPrefix("/net/")
            || path.contains("/Library/CloudStorage/") || path.contains("/Library/Mobile Documents/")
    }

    /// Icons are kept per modified date: an app shown while it was still being copied has a “can’t be opened” icon.
    private func key(_ url: URL, _ modified: Date?) -> NSString { "\(url.path)#\(modified?.timeIntervalSince1970 ?? 0)" as NSString }

    /// The icon already known for `url`, or for a local file the real icon now.
    /// For a slow location this returns nil without touching the disk; use `generic` and `load`.
    func cachedIcon(for url: URL, modified: Date?) -> NSImage? {
        let key = key(url, modified)
        if let i = icons.object(forKey: key) { return i }
        guard !Self.isSlowPath(url.path) else { return nil }
        let i = NSWorkspace.shared.icon(forFile: url.path)
        icons.setObject(i, forKey: key)
        return i
    }

    /// A stand-in icon for a type, made without reading the file.
    func generic(_ type: UTType) -> NSImage {
        let key = type.identifier as NSString
        if let i = typeIcons.object(forKey: key) { return i }
        let i = NSWorkspace.shared.icon(for: type)
        typeIcons.setObject(i, forKey: key)
        return i
    }

    /// Loads the real icon off the main thread.
    func load(_ url: URL, modified: Date?) async -> NSImage? {
        let key = key(url, modified)
        if let i = icons.object(forKey: key) { return i }
        let path = url.path
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let box: IconBox? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                Self.loader.addOperation {
                    // Scrolled away while waiting in line: skip the read, so icons still on screen come sooner.
                    cont.resume(returning: cancelled.withLock { $0 } ? nil : IconBox(NSWorkspace.shared.icon(forFile: path)))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        guard let image = box?.image else { return nil }
        icons.setObject(image, forKey: key)
        return image
    }

    func thumbnail(for item: FileItem, size: CGFloat) async -> NSImage? {
        let key = "\(item.url.path)#\(Int(size))#\(item.modified?.timeIntervalSince1970 ?? 0)" as NSString
        if let t = thumbs.object(forKey: key) { return t }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let req = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: size, height: size),
                                               scale: scale, representationTypes: .thumbnail)
        guard let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) else { return nil }
        let img = rep.nsImage
        thumbs.setObject(img, forKey: key)
        return img
    }
}

private final class IconBox: @unchecked Sendable {
    let image: NSImage
    init(_ image: NSImage) { self.image = image }
}

// MARK: - Quick Look (space bar, like GNOME's Sushi previewer)

@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLook()
    private var urls: [URL] = []
    /// The window whose selection is shown.
    private weak var window: WindowModel?

    func toggle(_ window: WindowModel) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil); return }
        let selected = window.activeTab.selectedItems.map(\.url)
        guard !selected.isEmpty else { return }
        self.window = window
        urls = selected
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    /// Shows the window's new selection, if its preview is open. With nothing selected, the last item stays.
    func follow(_ window: WindowModel) {
        guard window === self.window, QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return }
        let selected = window.activeTab.selectedItems.map(\.url)
        guard !selected.isEmpty, selected != urls else { return }
        let shown = panel.currentPreviewItem?.previewItemURL
        urls = selected
        panel.reloadData()
        panel.currentPreviewItemIndex = selected.firstIndex { $0 == shown } ?? 0
    }

    /// The preview has the keyboard while it's open: arrow keys it has no use for move the selection behind it.
    nonisolated func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        MainActor.assumeIsolated { event.type == .keyDown && window?.moveSelection(event) == true }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { urls.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        MainActor.assumeIsolated { urls[index] as NSURL }
    }
}

// MARK: - Misc actions

@MainActor
enum Actions {
    static func openInTerminal(_ folder: URL) {
        guard let term = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([folder], withApplicationAt: term, configuration: NSWorkspace.OpenConfiguration())
    }

    static func open(_ urls: [URL], with app: URL) {
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    static func chooseApp(for urls: [URL]) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Open"
        panel.message = "Choose an application to open the selected item"
        if panel.runModal() == .OK, let app = panel.url { open(urls, with: app) }
    }

    static func revealInFinder(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// The apps that open `item`, and the one that does by default. On a slow drive only its type is looked at: asking
    /// about the file itself reads it, so a share that stopped answering would freeze the window.
    static func openApps(for item: FileItem) -> (apps: [URL], standard: URL?) {
        let ws = NSWorkspace.shared, type = item.contentType ?? .data
        let slow = IconCache.isSlowPath(item.url.path)
        var seen = Set<String>()
        let apps = (slow ? ws.urlsForApplications(toOpen: type) : ws.urlsForApplications(toOpen: item.url)).filter { app in
            let name = FileManager.default.displayName(atPath: app.path)
            return seen.insert(name).inserted
        }
        return (Array(apps.prefix(25)), slow ? ws.urlForApplication(toOpen: type) : ws.urlForApplication(toOpen: item.url))
    }
}

// MARK: - Updates

/// Tells the user when GitHub has a newer release than this copy. It doesn't install it: Download opens the release
/// page, where the .dmg is.
enum Updates {
    static let releasesPage = URL(string: "https://github.com/binnih/macxplorer/releases/latest")!
    private static let latestRelease = URL(string: "https://api.github.com/repos/binnih/macxplorer/releases/latest")!
    private static let lastCheckKey = "lastUpdateCheck"

    /// At most once a day, and only speaks up when there is a new version.
    @MainActor static func checkDaily() {
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date, Date().timeIntervalSince(last) < 86_400 { return }
        UserDefaults.standard.set(Date(), forKey: lastCheckKey)   // now, so coming back during the request doesn't ask twice
        check(quiet: true)
    }

    /// `quiet`: say nothing when this copy is up to date or GitHub can't be reached.
    @MainActor static func check(quiet: Bool) {
        // A program run straight from `swift build` has no Info.plist, so there is nothing to compare.
        guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return }
        Task {
            let latest = await latestVersion()
            // Failed: dated 23 hours back, so the daily check tries again in an hour, not on every switch to the app.
            UserDefaults.standard.set(Date(timeIntervalSinceNow: latest == nil ? -82_800 : 0), forKey: lastCheckKey)
            let a = NSAlert()
            if let latest, isNewer(latest, than: current) {
                a.messageText = "MacXplorer \(latest) is available"
                a.informativeText = "You have version \(current). Download the new version, then drag it to Applications to replace this one."
                a.addButton(withTitle: "Download")
                a.addButton(withTitle: "Later")
                if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(releasesPage) }
            } else if !quiet {
                a.messageText = latest == nil ? "Couldn’t check for updates" : "MacXplorer is up to date"
                a.informativeText = latest == nil ? "GitHub couldn’t be reached. Try again later."
                                                  : "Version \(current) is the newest version."
                a.runModal()
            }
        }
    }

    /// The latest release's version, from its tag ("v1.2.2" gives "1.2.2"); nil if GitHub can't be reached.
    static func latestVersion() async -> String? {
        var request = URLRequest(url: latestRelease, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    /// Number by number, so 1.2.10 is newer than 1.2.9. shortcut: assumes x.y.z versions; "1.2.0" counts as newer
    /// than "1.2", so keep three numbers.
    static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }
}
