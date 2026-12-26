import Foundation
import AppKit
import Observation

/// One browser tab: a location, its history, its contents and the selection.
@MainActor @Observable
final class TabModel: Identifiable {
    let id = UUID()

    private(set) var location: Location
    private(set) var backStack: [Location] = []
    private(set) var forwardStack: [Location] = []
    /// GNOME-style path bar memory: deeper folders stay visible after going up.
    private(set) var pathTrail: URL?

    private(set) var items: [FileItem] = []
    private(set) var displayedItems: [FileItem] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    var selection: Set<URL> = []
    var anchor: URL?
    var cursor: URL?

    var viewMode: ViewMode
    var sortKey: SortKey = .name { didSet { sortChanged() } }
    var sortAscending = true { didSet { sortChanged() } }
    @ObservationIgnored private var loadingSort = false

    var searchActive = false
    var searchText = "" { didSet { if oldValue != searchText { runSearch() } } }
    var searchKind: SearchKind = .any { didSet { rebuild() } }
    var fullTextSearch = false { didSet { runSearch() } }
    private(set) var searchResults: [FileItem] = []
    private(set) var isSearching = false

    var editingLocation = false
    var locationText = ""

    @ObservationIgnored var gridColumns = 1
    @ObservationIgnored weak var window: WindowModel?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var reloadWork: DispatchWorkItem?
    /// Files that changed in place and must be read again.
    @ObservationIgnored private var changedNames: Set<String> = []
    @ObservationIgnored private var isRefreshing = false
    /// How long the last load took, in seconds.
    @ObservationIgnored private var loadTime = 0.0
    /// Something changed while a search was running: search once more when it's done.
    @ObservationIgnored private var searchAgain = false
    @ObservationIgnored private var searchedHidden = false
    @ObservationIgnored private var pendingSelection: Set<String>?
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var started = false
    /// An undo step can keep a closed tab alive and make it reload; it must not start watching its folder again.
    @ObservationIgnored private var closed = false

    init(location: Location, window: WindowModel?) {
        self.location = location
        self.window = window
        self.viewMode = Library.shared.defaultViewMode
        self.pathTrail = self.location.folderURL
        loadSort()
    }

    // MARK: Sort memory

    /// What the sort is remembered under: the folder's path, or the place's name (Recent, Starred…).
    var sortPlace: String { location.folderURL?.standardizedFileURL.path ?? location.title }

    private func loadSort() {
        let (key, asc) = Library.shared.sort(for: sortPlace)
        loadingSort = true
        if sortKey != key { sortKey = key }
        if sortAscending != asc { sortAscending = asc }
        loadingSort = false
    }

    private func sortChanged() {
        guard !loadingSort else { return }
        Library.shared.rememberSort(sortKey, ascending: sortAscending, for: sortPlace)
        rebuild()
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        observer = NotificationCenter.default.addObserver(forName: .macxplorerLibraryChanged, object: nil, queue: .main) { [weak self] note in
            let all = (note.userInfo?["reload"] as? Bool) ?? false
            let starred = (note.userInfo?["reloadStarred"] as? Bool) ?? false
            MainActor.assumeIsolated {
                guard let self else { return }
                if all || (starred && self.location == .starred) { self.reload() } else { self.rebuild() }
                // A search leaves hidden files out, so they must be searched for once they are to be shown.
                if self.isShowingSearchResults && Library.shared.showHidden && !self.searchedHidden { self.runSearch() }
            }
        }
        reload()
    }

    func close() {
        closed = true
        loadTask?.cancel()
        searchTask?.cancel()
        stopWatching()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        // Undo steps keep a closed tab alive for as long as the window is open; its lists aren't needed anymore.
        items = []
        displayedItems = []
        searchResults = []
    }

    // MARK: Derived state

    var title: String { location.title }
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }
    var canGoUp: Bool { location.folderURL.map { $0.path != "/" } ?? false }
    var canSearch: Bool { location != .otherLocations }
    var isShowingSearchResults: Bool { searchActive && !trimmedQuery.isEmpty }
    var showsLocationColumn: Bool { isShowingSearchResults || location == .recent || location == .starred }
    var trimmedQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var searchPlaceholder: String {
        location.folderURL != nil ? "Search \(title) and subfolders" : "Filter \(title)"
    }

    var selectedItems: [FileItem] { displayedItems.filter { selection.contains($0.url) } }

    func items(for urls: Set<URL>) -> [FileItem] { displayedItems.filter { urls.contains($0.url) } }

    /// Context-menu targets: the whole selection if the clicked item is in it, otherwise just that item.
    func targets(for item: FileItem) -> [FileItem] {
        selection.contains(item.url) ? selectedItems : [item]
    }

    var statusText: String? {
        let sel = selectedItems
        guard !sel.isEmpty else { return nil }
        if sel.count == 1 {
            let i = sel[0]
            if i.isDirectory {
                if let c = i.childCount { return "“\(i.name)” selected (containing \(c) item\(c == 1 ? "" : "s"))" }
                return "“\(i.name)” selected"
            }
            return "“\(i.name)” selected (\(i.sizeDescription))"
        }
        let folders = sel.filter(\.isDirectory).count
        let files = sel.count - folders
        let bytes = Fmt.bytes(sel.compactMap(\.size).reduce(0, +))
        if files == 0 { return "\(folders) folders selected" }
        if folders == 0 { return "\(files) items selected (\(bytes))" }
        return "\(folders) folder\(folders == 1 ? "" : "s") selected, \(files) other item\(files == 1 ? "" : "s") selected (\(bytes))"
    }

    // MARK: Navigation

    func go(to loc: Location, select: [URL] = [], mount: Bool = true) {
        if loc == location {
            if !select.isEmpty { applySelection(Set(select.map(\.path))) }
            return
        }
        // After a mount, go straight there: mounting again could loop forever if the folder still isn't there.
        if mount, let url = loc.folderURL,
           Volumes.shared.mountIfNeeded(url, done: { [weak self] in self?.go(to: .folder($0), select: select, mount: false) }) { return }
        backStack.append(location)
        forwardStack.removeAll()
        navigate(to: loc, select: select)
    }

    func goBack() {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(location)
        navigate(to: prev, select: childToSelect(goingTo: prev))
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(location)
        navigate(to: next, select: [])
    }

    func goUp() {
        guard canGoUp, let url = location.folderURL else { return }
        go(to: .folder(url.deletingLastPathComponent()), select: [url])
    }

    func goHome() { go(to: .home) }

    private func childToSelect(goingTo loc: Location) -> [URL] {
        guard let cur = location.folderURL, let dest = loc.folderURL,
              cur.deletingLastPathComponent().path == dest.path else { return [] }
        return [cur]
    }

    private func navigate(to loc: Location, select: [URL]) {
        location = loc
        followTrail()
        selection = []
        anchor = nil
        cursor = nil
        searchTask?.cancel()
        searchActive = false
        searchText = ""
        searchResults = []
        isSearching = false
        editingLocation = false
        errorMessage = nil
        items = []
        displayedItems = []
        pendingSelection = select.isEmpty ? nil : Set(select.map(\.path))
        stopWatching()
        // The pause after a slow load belongs to the folder just left.
        reloadWork?.cancel()
        reloadWork = nil
        loadTime = 0
        reload()
    }

    /// Sets the sort and the path bar for the location just set.
    private func followTrail() {
        loadSort()
        if let url = location.folderURL {
            if let t = pathTrail, FileNaming.isAncestor(url.path, of: t.path) {
                // keep the deeper trail
            } else {
                pathTrail = url
            }
        }
    }

    // MARK: Loading

    func reload() {
        guard !closed else { return }
        let asked = location
        let starred = Array(Library.shared.starred)
        let count = Library.shared.countFolderItems
        let changed: @Sendable () -> Void = { [weak self] in Task { @MainActor in self?.scheduleReload() } }
        let filesChanged: @Sendable (Set<String>) -> Void = { [weak self] names in
            Task { @MainActor [weak self] in
                self?.changedNames.formUnion(names)
                self?.refreshChanged()
            }
        }
        loadTask?.cancel()
        isLoading = true
        let start = Date()
        loadTask = Task { [weak self] in
            let (loc, watch, result) = await Task.detached(priority: .userInitiated) {
                () -> (Location, DispatchSourceFileSystemObject?, Result<[FileItem], Error>) in
                let loc = asked.resolvingLinks
                // Watched before it's listed, so a change made meanwhile isn't missed. Anew on every reload: a folder
                // deleted and made again keeps its path, but the old watch doesn't see it. While it's gone, its parent
                // is watched for its return.
                let watch = loc.folderURL.flatMap {
                    Self.watch($0, changed: changed, filesChanged: filesChanged) ?? Self.watch($0.deletingLastPathComponent(), changed: changed)
                }
                let result = Result { () throws -> [FileItem] in
                    switch loc {
                    case .folder(let url): return try loc.isTrash ? Loader.trash() : Loader.list(url, countChildren: false)
                    case .recent: return Loader.recent()
                    case .starred: return starred.compactMap { FileItem(url: URL(fileURLWithPath: $0), countChildren: count) }
                    case .otherLocations: return []
                    }
                }
                return (loc, watch, result)
            }.value
            guard let self, !Task.isCancelled, asked == self.location else { watch?.cancel(); return }
            self.stopWatching()
            self.watcher = watch
            if loc != asked {   // a link: the tab moves to the real folder, without a history step
                if self.backStack.last == loc { self.backStack.removeLast() }   // a link to the folder it came from
                self.location = loc
                self.followTrail()
            }
            self.isLoading = false
            switch result {
            case .success(let list):
                self.items = list
                self.errorMessage = nil
            case .failure(let e):
                self.items = []
                self.errorMessage = Self.describe(e, loc)
            }
            self.rebuild()
            self.refreshChanged()
            if count, case .success(let list) = result, list.contains(where: \.isDirectory) {
                self.fillChildCounts(list, for: loc)
            }
            // Restarting a running search on every change would never let it finish in a busy folder.
            if self.isShowingSearchResults {
                if self.isSearching { self.searchAgain = true } else { self.runSearch() }
            }
            self.loadTime = Date().timeIntervalSince(start)
            if let p = self.pendingSelection {
                self.pendingSelection = nil
                self.applySelection(p)
            }
        }
    }

    /// Second loading pass: folder item counts can be slow (network and cloud folders),
    /// so the listing appears first and the counts fill in afterwards.
    private func fillChildCounts(_ list: [FileItem], for loc: Location) {
        loadTask = Task { [weak self] in
            // Stops when the tab reloads or goes elsewhere, so counts don't pile up in a busy network folder.
            let counts: [URL: Int] = await inBackground(priority: .utility) {
                var counts: [URL: Int] = [:]
                for item in list where item.isDirectory && !Task.isCancelled { counts[item.url] = FileItem.childCount(item.url) }
                return counts
            }
            guard let self, !Task.isCancelled, loc == self.location else { return }
            // Only the counts: a file may have been read again meanwhile.
            self.items = self.items.map { item in
                var copy = item
                copy.childCount = counts[item.url]
                return copy
            }
            self.rebuild()
        }
    }

    /// Reads the files that changed in place again, and only those: listing a big or a network folder anew is slow.
    /// One read at a time, and none during a load, so an older answer never replaces a newer one.
    private func refreshChanged() {
        guard !changedNames.isEmpty, !isRefreshing, !isLoading, !closed else { return }
        let names = changedNames, seen = watcher
        let stale = items.filter { names.contains($0.name) }
        changedNames = []
        guard !stale.isEmpty else { return }
        isRefreshing = true
        Task {
            let fresh: [URL: FileItem] = await inBackground(priority: .utility) {
                var fresh: [URL: FileItem] = [:]
                for old in stale {
                    var url = old.url
                    url.removeAllCachedResourceValues()
                    guard var item = FileItem(url: url) else { continue }   // gone: the folder reloads for that
                    item.childCount = old.childCount
                    if item != old { fresh[old.url] = item }
                }
                return fresh
            }
            isRefreshing = false
            if isLoading || watcher !== seen {
                changedNames.formUnion(names)   // the folder was listed meanwhile, before or after this read
            } else if !fresh.isEmpty {
                items = items.map { fresh[$0.url] ?? $0 }
                // Sorting by name is slow in a big folder, and the names are the same.
                if sortKey == .size || sortKey == .modified { rebuild() } else if !isShowingSearchResults {
                    displayedItems = displayedItems.map { fresh[$0.url] ?? $0 }
                }
            }
            refreshChanged()
        }
    }

    private func applySelection(_ paths: Set<String>) {
        let hits = displayedItems.filter { paths.contains($0.url.path) }
        selection = Set(hits.map(\.url))
        cursor = hits.first?.url
        anchor = hits.first?.url
    }

    private static func describe(_ e: Error, _ loc: Location) -> String {
        let ns = e as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoPermissionError {
            if loc.isTrash {
                return "macOS protects the Trash. Give MacXplorer Full Disk Access in System Settings › Privacy & Security to browse it here."
            }
            return "You don’t have permission to view the contents of “\(loc.title)”."
        }
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileReadNoSuchFileError {
            return "The folder “\(loc.title)” doesn’t exist."
        }
        return e.localizedDescription
    }

    /// Reloads soon, after a change in the folder. In a folder that keeps changing, a load that is still running is
    /// left to finish first, and one that took long is followed by a pause of the same length.
    func scheduleReload() {
        guard reloadWork == nil, !closed else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reloadWork = nil
                if self.isLoading { self.scheduleReload() } else { self.reload() }
            }
        }
        reloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.25, loadTime), execute: work)
    }

    /// Calls `changed` when something in `url` is added, removed or renamed, or its drive is unplugged, and
    /// `filesChanged` with the names of files in it that were written to where they are. Off the main
    /// thread, like its queue: on a share, opening and closing the folder each wait on the server.
    private nonisolated static func watch(_ url: URL, changed: @escaping @Sendable () -> Void,
                                          filesChanged: (@Sendable (Set<String>) -> Void)? = nil) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let queue = DispatchQueue(label: "folder-watch", qos: .utility)
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .link, .revoke],
                                                            queue: queue)
        let stream = filesChanged.flatMap { FileChanges(folder: url, changed: changed, filesChanged: $0).start(on: queue) }
        src.setEventHandler(handler: changed)
        src.setCancelHandler {
            Darwin.close(fd)
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        src.resume()
        return src
    }

    private func stopWatching() {
        watcher?.cancel()
        watcher = nil
    }

    func rebuild() {
        let lib = Library.shared
        let q = trimmedQuery
        var base: [FileItem]
        if searchActive && !q.isEmpty {
            base = location.folderURL != nil ? searchResults : items.filter { $0.name.localizedStandardContains(q) }
        } else {
            base = items
        }
        if !lib.showHidden { base = base.filter { !$0.isHidden } }
        if searchActive { base = base.filter { searchKind.matches($0) } }
        // Recent keeps its last-used order until a sort is chosen there.
        if location != .recent || isShowingSearchResults || lib.hasOwnSort(for: sortPlace) {
            let key = sortKey, asc = sortAscending, ff = lib.foldersFirst
            base.sort { Self.ordered($0, $1, key, asc, ff) }
        }
        displayedItems = base
        let valid = Set(base.map(\.url))
        if !selection.isSubset(of: valid) { selection.formIntersection(valid) }
    }

    private static func ordered(_ a: FileItem, _ b: FileItem, _ key: SortKey, _ asc: Bool, _ ff: Bool) -> Bool {
        if ff && a.isDirectory != b.isDirectory { return a.isDirectory }
        let r: ComparisonResult
        switch key {
        case .name: r = a.name.localizedStandardCompare(b.name)
        case .size: r = a.sortSize == b.sortSize ? .orderedSame : (a.sortSize < b.sortSize ? .orderedAscending : .orderedDescending)
        case .type: r = a.kind.localizedStandardCompare(b.kind)
        case .modified: r = a.sortDate.compare(b.sortDate)
        }
        if r == .orderedSame { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
        return asc ? r == .orderedAscending : r == .orderedDescending
    }

    // MARK: Search

    func beginSearch(with text: String? = nil) {
        guard canSearch else { return }
        editingLocation = false
        searchActive = true
        if let text { searchText = text }
        rebuild()
    }

    func endSearch() {
        searchTask?.cancel()
        searchActive = false
        searchText = ""
        searchResults = []
        isSearching = false
        rebuild()
    }

    private func runSearch() {
        searchTask?.cancel()
        searchAgain = false
        let q = trimmedQuery
        guard searchActive, !q.isEmpty, case .folder(let root) = location else {
            searchResults = []
            isSearching = false
            rebuild()
            return
        }
        isSearching = true
        rebuild()   // show the previous results (or a spinner) instead of the unfiltered folder
        let hidden = Library.shared.showHidden
        searchedHidden = hidden
        let full = fullTextSearch
        searchTask = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            let results = Loader.search(root: root, query: q, showHidden: hidden, fullText: full,
                                        isCancelled: { Task.isCancelled })
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.trimmedQuery == q, self.location == .folder(root) else { return }
                self.searchResults = results
                self.isSearching = false
                self.rebuild()
                if self.searchAgain { self.runSearch() }
            }
        }
    }

    /// "12 results", and whether there may be more: a search stops at a limit, before the kind filter.
    var searchCount: String {
        let n = displayedItems.count, limit = Loader.searchLimit(fullText: fullTextSearch)
        return "\(n) result\(n == 1 ? "" : "s")" + (searchResults.count < limit ? "" : ", stopped at the first \(limit.formatted()) matches")
    }

    // MARK: Location entry

    func beginLocationEdit() {
        searchActive = false
        locationText = location.folderURL?.path ?? ""
        editingLocation = true
    }

    func commitLocation() {
        var text = locationText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { editingLocation = false; return }
        switch text {
        case "recent:///", "recent:": editingLocation = false; go(to: .recent); return
        case "starred:///", "starred:": editingLocation = false; go(to: .starred); return
        case "trash:///", "trash:": editingLocation = false; go(to: .trash); return
        case "other-locations:///", "computer:///": editingLocation = false; go(to: .otherLocations); return
        default: break
        }
        if text.hasPrefix("file://"), let u = URL(string: text) { text = u.path }
        if text.contains("://") {
            if let u = URL(string: text) { NSWorkspace.shared.open(u) }
            editingLocation = false
            return
        }
        text = (text as NSString).expandingTildeInPath
        // With isDirectory given, making a URL doesn't ask the disk, which could be a share that stopped answering.
        if !text.hasPrefix("/"), let base = location.folderURL { text = base.appendingPathComponent(text, isDirectory: false).path }
        let url = URL(fileURLWithPath: text, isDirectory: false).standardizedFileURL
        let typed = locationText
        Task {
            // Off the main thread: a path on a share that stopped answering would freeze the window.
            let isFolder = await inBackground { () -> Bool? in   // nil: nothing there
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
                return isDir.boolValue && (try? url.resourceValues(forKeys: [.isPackageKey]))?.isPackage != true
            }
            // Given up meanwhile (Escape, or another folder), or something else was typed.
            guard editingLocation, locationText == typed else { return }
            guard let isFolder else { window?.showError("Unable to find the requested location “\(typed)”."); return }
            editingLocation = false
            if isFolder { go(to: .folder(url)) } else { go(to: .folder(url.deletingLastPathComponent()), select: [url]) }
        }
    }

    // MARK: Selection

    func click(_ item: FileItem, modifiers: NSEvent.ModifierFlags) {
        window?.clearFirstResponder()
        if modifiers.contains(.command) {
            if selection.contains(item.url) { selection.remove(item.url) } else { selection.insert(item.url) }
            anchor = item.url
        } else if modifiers.contains(.shift), let a = anchor,
                  let ai = displayedItems.firstIndex(where: { $0.url == a }),
                  let bi = displayedItems.firstIndex(where: { $0.url == item.url }) {
            selection = Set(displayedItems[min(ai, bi)...max(ai, bi)].map(\.url))
        } else {
            selection = [item.url]
            anchor = item.url
        }
        cursor = item.url
    }

    func clearSelectionFromBackground() {
        window?.clearFirstResponder()
        selection = []
    }

    func selectAll() { selection = Set(displayedItems.map(\.url)) }

    func moveCursor(_ delta: Int, extend: Bool) {
        let list = displayedItems
        guard !list.isEmpty else { return }
        let n: Int
        if let c = cursor, let i = list.firstIndex(where: { $0.url == c }) {
            n = min(max(i + delta, 0), list.count - 1)
        } else {
            n = delta >= 0 ? 0 : list.count - 1
        }
        moveCursor(to: n, extend: extend)
    }

    func moveCursor(to n: Int, extend: Bool) {
        let list = displayedItems
        guard list.indices.contains(n) else { return }
        let url = list[n].url
        if extend, let a = anchor, let ai = list.firstIndex(where: { $0.url == a }) {
            selection = Set(list[min(ai, n)...max(ai, n)].map(\.url))
        } else {
            selection = [url]
            anchor = url
        }
        cursor = url
    }

    // MARK: Opening

    func open(_ targets: [FileItem]) {
        guard !targets.isEmpty else { return }
        let dirs = targets.filter(\.isDirectory)
        let files = targets.filter { !$0.isDirectory }
        if dirs.count == 1 && files.isEmpty {
            go(to: .folder(dirs[0].url))
            return
        }
        for d in dirs { window?.newTab(.folder(d.url), activate: false) }
        for f in files { NSWorkspace.shared.open(f.url) }
    }

    func openSelection() { open(selectedItems) }

    func openInNewTabs(_ targets: [FileItem]) {
        for d in targets where d.isDirectory { window?.newTab(.folder(d.url), activate: false) }
    }

    func openInNewWindow(_ targets: [FileItem]) {
        for d in targets where d.isDirectory { window?.openWindowHandler?(d.url) }
    }

    func openItemLocation(_ item: FileItem) {
        go(to: .folder(item.url.deletingLastPathComponent()), select: [item.url])
    }

    func setViewMode(_ m: ViewMode) {
        viewMode = m
        Library.shared.defaultViewMode = m
    }

    // MARK: Undo

    /// `target` lets `removeAllActions(withTarget:)` take back just this step; the tab if not given.
    private func registerUndo(_ name: String, target: AnyObject? = nil, _ handler: @escaping @MainActor (TabModel) -> Void) {
        guard let um = window?.undoManager else { return }
        // The undo manager doesn't keep its target alive and crashes once it's gone, so the step holds on to the tab
        // (and its target): Undo then also works after the tab is closed.
        um.registerUndo(withTarget: target ?? self) { _ in MainActor.assumeIsolated { handler(self) } }
        um.setActionName(name)
        window?.undoRegistered()
    }

    /// Undo of creating `urls`: moves each to the Trash only if it is still the item that was created, so a
    /// different file that has taken its path since is left alone. The identities are read off the main thread:
    /// on a network share each lookup waits on the server.
    /// `replaced` (place, where it is in the Trash) then goes back to its place. `toast` is shown with an Undo button once
    /// there is a step for it to undo.
    private func registerTrashUndo(_ name: String, _ urls: [URL], replaced: [(URL, URL)] = [], toast: String? = nil) {
        Task { [weak self] in
            let ids = await Task.detached { urls.map(FileIdentity.init) }.value
            self?.registerUndo(name) { tab in tab.trash(FileIdentity.unchanged(urls, ids), restoring: replaced, toast: false, name: name) }
            if let toast { self?.window?.showToast(toast, undo: true) }
        }
    }

    /// Called by undo and redo. The moves run off the main thread (on a network share each one waits on the server),
    /// but the opposite step is registered at once, inside the undo or redo call, so the undo manager files it as
    /// the redo (or the next undo) instead of a new step; it replays only what really moved. `pairs` is read once
    /// `after` (the step being undone) has finished, so an undo pressed while that step still runs waits for it.
    /// The opposite step goes backwards, since one item can have made room for the next.
    func performMoves(_ pairs: @escaping @MainActor () -> [(URL, URL)], after: Task<Void, Never>? = nil, name: String) {
        let moved = MovedPairs()
        registerUndo(name, target: moved) { $0.performMoves({ flipped(moved.pairs) }, after: moved.task, name: name) }
        Operations.shared.running += 1
        moved.task = Task {
            await after?.value
            let list = pairs()
            let (done, errors) = await Task.detached { Self.moveAll(list) }.value
            Operations.shared.running -= 1
            moved.pairs = done
            if done.isEmpty { window?.undoManager?.removeAllActions(withTarget: moved) }   // nothing to take back
            for (from, to) in done { Library.shared.itemMoved(from: from, to: to) }
            if let cur = location.folderURL {
                let here = done.map(\.1).filter { $0.deletingLastPathComponent().path == cur.path }
                if !here.isEmpty { pendingSelection = Set(here.map(\.path)) }
            }
            if !errors.isEmpty { window?.showError(errors.joined(separator: "\n")) }
            window?.reloadAllTabs()
        }
    }

    /// One after the other. Never replaces anything.
    private nonisolated static func moveAll(_ list: [(URL, URL)]) -> (done: [(URL, URL)], errors: [String]) {
        var done: [(URL, URL)] = [], errors: [String] = []
        for (from, to) in list {
            do {
                try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: from, to: to)
                done.append((from, to))
            } catch {
                errors.append("\(from.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return (done, errors)
    }

    // MARK: Clipboard

    func copy(_ urls: [URL], cut: Bool) {
        guard !urls.isEmpty else { return }
        FileClipboard.shared.set(urls, cut: cut)
        window?.showToast(cut ? "\(urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) items") will be moved if you paste"
                              : "\(urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) items") copied", undo: false)
    }

    func paste(into dest: URL? = nil) {
        guard let dest = dest ?? location.folderURL else { return }
        let (urls, cut) = FileClipboard.shared.read()
        guard !urls.isEmpty else { return }
        transfer(urls, to: dest, move: cut)   // the cut is cleared in finishTransfer, once something moved
    }

    // MARK: Transfers (copy / move, off the main thread)

    /// `moved` is set for the undo and redo of a move: they register their own inverse right away, so this
    /// registers no undo step and hands them what was actually moved (names included) instead.
    /// `names` gives the items their names from before. `resolve` decides about names that are taken; undo and redo don't ask.
    func transfer(_ urls: [URL], to dest: URL, move: Bool, names: [URL: String] = [:], restores: Bool = false, resolve: @escaping ClashResolver = Clash.ask,
                  moved: (@MainActor ([(URL, URL)]) -> Void)? = nil) {
        let op = FileOperation(sources: urls, destination: dest, move: move, names: names, restores: restores, resolve: moved == nil ? resolve : nil)
        op.onFinish = { [weak self] op in
            // Not left to the tab: it may have been closed while the move ran, and bookmarks, stars and a pending
            // Cut must follow the items anyway.
            if move && !op.completed.isEmpty {
                for (a, b) in op.completed { Library.shared.itemMoved(from: a, to: b) }
                if op.completed.contains(where: { FileClipboard.shared.isCut($0.0) }) { FileClipboard.shared.clearCut() }
            }
            moved?(op.completed)
            // Stopping on purpose isn't an error; the panel already says what happened.
            self?.finishTransfer(op, errors: op.phase == .cancelled ? [] : op.errors, registersUndo: moved == nil)
        }
        op.start()
        window?.operationStarted(op)
    }

    private func finishTransfer(_ op: FileOperation, errors: [String], registersUndo: Bool) {
        let pairs = op.completed
        if !pairs.isEmpty {
            if op.move && registersUndo {
                let step = MoveStep(op)
                registerMoveUndo(op.restores ? "Restore" : "Move") { step }
                window?.showToast(op.title, undo: true)
            } else if registersUndo {
                registerTrashUndo("Copy", pairs.map(\.1), replaced: op.result.replaced, toast: op.title)
            }
            if op.destination.path == location.folderURL?.path { pendingSelection = Set(pairs.map { $0.1.path }) }
            window?.reloadAllTabs()
        }
        if !errors.isEmpty { window?.showError(errors.joined(separator: "\n")) }
    }

    /// Undo of a move (`moved()` gives what it did), going back through the transfer engine: between
    /// drives it is a full copy, so it needs progress and Stop. The opposite step is registered at once, inside
    /// the undo or redo call, so the undo manager files it as the redo (or the next undo) instead of a new step.
    /// It replays what this step really moved: an item gets its old name back, or "name (2)" if that was taken
    /// meanwhile, and then the redo must move that one, not the new item now holding the old name. `after` is the step
    /// being undone: an Undo or Redo pressed while it still runs waits for it before reading what it moved.
    private func registerMoveUndo(_ name: String, after: Task<Void, Never>? = nil, _ moved: @escaping @MainActor () -> MoveStep) {
        registerUndo(name) { tab in
            let done = DoneMove()   // filled in as the moves below finish
            done.task = Task {
                await after?.value
                let step = moved()
                let folders = Array(step.removedFolders.reversed()), before = flipped(step.last), last = flipped(step.first)
                let (first, errors) = await Task.detached {
                    for (u, mode) in folders {
                        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true, attributes: [.posixPermissions: Int(mode)])
                    }
                    return Self.moveAll(before)
                }.value
                done.step.first = first
                done.step.madeFolders = folders.map(\.0)
                let moves = step.groups.map { group in
                    Task {
                        let names = Dictionary(group.pairs.map { ($0.1, $0.0.path(in: group.from)) }, uniquingKeysWith: { a, _ in a })
                        let pairs = await withCheckedContinuation { finished in
                            tab.transfer(group.pairs.map(\.1), to: group.from, move: true, names: names) { finished.resume(returning: $0) }
                        }
                        return MoveStep.Group(from: group.to, to: group.from.resolvingSymlinksInPath(), pairs: pairs)
                    }
                }
                for m in moves { done.step.groups.append(await m.value) }
                let made = Array(step.madeFolders.reversed())
                let (removed, end) = await Task.detached { (TransferEngine.removeEmptied(made), Self.moveAll(last)) }.value
                done.step.removedFolders = removed
                done.step.last = end.done
                if !(errors + end.errors).isEmpty { tab.window?.showError((errors + end.errors).joined(separator: "\n")) }
                if !(folders.isEmpty && removed.isEmpty && first.isEmpty && end.done.isEmpty) { tab.window?.reloadAllTabs() }
            }
            tab.registerMoveUndo(name, after: done.task) { done.step }
        }
    }

    func handleDrop(_ providers: [NSItemProvider], into dest: URL) -> Bool {
        let forceCopy = NSEvent.modifierFlags.contains(.option)
        Task {
            let urls = await providers.fileURLs()
            guard !urls.isEmpty else { return }
            if dest.path == Location.trashURL.path { trash(urls); return }
            // Asking which volume a file is on can block on a busy network drive.
            let move = await Task.detached { !forceCopy && urls.allSatisfy { Loader.sameVolume($0, dest) } }.value
            transfer(urls, to: dest, move: move)
        }
        return true
    }

    // MARK: Trash & delete

    func trashSelection() { trash(selectedItems.map(\.url)) }

    /// Returns the work, which runs in the background. `name` names its undo step: the undo of "New Folder" trashes
    /// the folder, and its redo must still read "Redo New Folder". `replaced` (place, where it is in the Trash) goes back to
    /// its place after that, where it is free. Tests pass their own `fm`.
    @discardableResult
    func trash(_ urls: [URL], restoring replaced: [(URL, URL)] = [], toast: Bool = true, name: String = "Move to Trash", fm: FileManager = .default) -> Task<Void, Never>? {
        guard !urls.isEmpty || !replaced.isEmpty else { return nil }
        if location.isTrash && !urls.isEmpty && urls.allSatisfy(Location.inTrash) {
            window?.confirmDeletePermanently(urls)
            return nil
        }
        // Registered at once, like performMoves: undo of a copy trashes through here, and this must be its redo.
        let trashed = MovedPairs()
        registerUndo(name, target: trashed) {
            $0.performMoves({ flipped(trashed.pairs) }, after: trashed.task, name: name)
        }
        let step = window?.undoSteps
        Operations.shared.running += 1
        trashed.task = Task {
            // Off the main thread: on a network share each item waits on the server.
            let (pairs, noTrash, errors) = await Task.detached { () -> ([(URL, URL)], [URL], [String]) in
                var pairs: [(URL, URL)] = [], noTrash: [URL] = [], errors: [String] = []
                for u in urls {
                    var out: NSURL?
                    do {
                        try fm.trashItem(at: u, resultingItemURL: &out)
                        if let o = out as URL? { pairs.append((u, o)) }
                    } catch {
                        // A read-only disk gives this error too, but nothing can be deleted there.
                        if (error as? CocoaError)?.code == .featureUnsupported,
                           (try? u.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly != true { noTrash.append(u) }
                        errors.append("\(u.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                let back = Self.moveAll(replaced.filter { !FileNaming.occupied($0.0.path) }.map { ($0.1, $0.0) })
                return (pairs + back.done, noTrash, errors + back.errors)
            }.value
            Operations.shared.running -= 1
            trashed.pairs = pairs
            if pairs.isEmpty { window?.undoManager?.removeAllActions(withTarget: trashed) }   // nothing to take back
            // Its Undo button undoes the latest step, so only while that's still this one.
            if !pairs.isEmpty && toast && window?.undoSteps == step {
                window?.showToast(pairs.count == 1 ? "“\(pairs[0].0.lastPathComponent)” moved to trash"
                                                   : "\(pairs.count) items moved to trash", undo: true)
            }
            // Many network drives have no Trash: offer to delete instead, like Finder. Not for Undo (no toast): a folder
            // it made may hold newer files by now. Never while a delete prompt is open, since its items would change
            // just as the user clicks Delete.
            if toast && !noTrash.isEmpty && noTrash.count == errors.count && window?.deletePrompt == false {
                window?.confirmDeletePermanently(noTrash, noTrash: true)
            } else if !errors.isEmpty {
                window?.showError(errors.joined(separator: "\n"))
            }
            window?.reloadAllTabs()
        }
        return trashed.task
    }

    /// Moves items in the Trash back to where they came from, making their folder again if it is gone. Those whose place
    /// macOS didn't note stay in the Trash, and the user is told. Returns the work up to the start of the moves.
    @discardableResult
    func restore(_ urls: [URL], resolve: @escaping ClashResolver = Clash.ask) -> Task<Void, Never> {
        Task {
            typealias Move = (dest: URL, names: [URL: String])
            func plan(settled: Bool) async -> [Move] {
                await inBackground {
                    // One move for each drive's Trash, to the innermost folder that is there and holds all the places.
                    Dictionary(grouping: urls) { $0.deletingLastPathComponent() }.compactMap { trash, items in
                        let noted = TrashPlaces.read(trash, settled: settled)
                        let places = items.compactMap { u in noted[u.lastPathComponent].map { (u, $0) } }
                        guard var dest = places.first?.1.deletingLastPathComponent() else { return nil }
                        while dest.path != "/" && !(TrashPlaces.isFolder(dest) && places.allSatisfy { FileNaming.isAncestor(dest.path, of: $0.1.path) }) {
                            dest = dest.deletingLastPathComponent()
                        }
                        return (dest, Dictionary(places.map { ($0.0, $0.1.path(in: dest)) }, uniquingKeysWith: { a, _ in a }))
                    }
                }
            }
            func unknown(_ moves: [Move]) -> [URL] { urls.filter { u in !moves.contains { $0.names[u] != nil } } }
            var moves = await plan(settled: false)
            if !unknown(moves).isEmpty {   // the notes may not have been written yet
                try? await Task.sleep(for: .seconds(3))
                moves = await plan(settled: true)
            }
            for m in moves {
                transfer(urls.filter { m.names[$0] != nil }, to: m.dest, move: true, names: m.names, restores: true, resolve: resolve)
            }
            let left = unknown(moves)
            if !left.isEmpty {
                window?.showError((left.count == 1 ? "macOS has no record of where “\(left[0].lastPathComponent)” was, so it’s still in the Trash."
                                                   : "macOS has no record of where \(left.count) of the items were, so they’re still in the Trash.")
                                  + " To get \(left.count == 1 ? "it" : "them") back, use Cut, then Paste in the folder you want.")
            }
        }
    }

    func deletePermanently(_ urls: [URL]) {
        guard let first = urls.first else { return }
        run(FileOperation(.delete, urls, in: first.deletingLastPathComponent()) { TransferEngine.delete(urls, control: $0, counter: $1) }) { tab, _ in
            tab.window?.reloadAllTabs()
        }
    }

    /// Starts `op`, a job that isn't a copy or move, and when it has ended shows its errors after calling `ended`.
    private func run(_ op: FileOperation, ended: @escaping @MainActor (TabModel, FileOperation) -> Void) {
        op.onFinish = { [weak self] op in
            guard let self else { return }
            ended(self, op)
            // Stopping on purpose isn't an error; the panel already says what happened.
            if op.phase != .cancelled && !op.errors.isEmpty { self.window?.showError(op.errors.joined(separator: "\n")) }
        }
        op.start()
        window?.operationStarted(op)
    }

    func emptyTrash() {
        let trash = Location.trashURL
        guard let contents = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) else {
            // No direct access to ~/.Trash: ask Finder to do it. It answers only when it's done.
            Operations.shared.running += 1
            Task {
                let r = await inBackground { Shell.run("/usr/bin/osascript", ["-e", "tell application \"Finder\" to empty trash"]) }
                Operations.shared.running -= 1
                if r.status != 0 { window?.showError("Couldn’t empty the Trash: \(r.output)") }
                reload()
            }
            return
        }
        // Items trashed on other drives sit in that drive's own trash. Listed off the main thread,
        // since a network drive can be slow to answer.
        let others = Volumes.shared.list.filter { !$0.isRoot }.map { $0.url.appendingPathComponent(".Trashes/\(getuid())", isDirectory: true) }
        Task {
            let more = await Task.detached {
                others.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            }.value
            deletePermanently(contents + more)
        }
    }

    // MARK: Create / rename

    // Rename, New Folder, New Document and Make Link touch the disk off the main thread: on a network share each
    // call waits on the server, and one that stopped answering would freeze the window until macOS gives up. Making a
    // URL without isDirectory asks the disk too.

    /// Returns the work, which runs in the background. Asks first if a file would lose or change its extension, unless `confirmed`.
    @discardableResult
    func rename(_ url: URL, to newName: String, confirmed: Bool = false) -> Task<Void, Never>? {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != url.lastPathComponent else { return nil }
        guard !name.contains("/") else { window?.showError("File names cannot contain “/”."); return nil }
        let dest = url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
        // A case-only change "exists" on a case-insensitive disk; moveItem still renames it there, and on a
        // case-sensitive disk it refuses to replace the other file (rename(2) would overwrite it).
        let caseOnly = dest.path.lowercased() == url.path.lowercased()
        let old = FileNaming.kind(url.lastPathComponent), new = FileNaming.kind(name)
        return Task {
            if !confirmed && !old.isEmpty && old.lowercased() != new.lowercased() {
                let plainFolder = await inBackground {
                    let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                    return v?.isDirectory == true && v?.isPackage != true
                }
                if !plainFolder {
                    window?.extensionChange = ExtensionChange(url: url, name: name, old: old, new: new)
                    return
                }
            }
            let failure = await inBackground { () -> String? in
                if !caseOnly && FileManager.default.fileExists(atPath: dest.path) {
                    return "The name “\(name)” is already used in this location. Please use a different name."
                }
                do { try FileManager.default.moveItem(at: url, to: dest) } catch { return error.localizedDescription }
                return nil
            }
            if let failure { window?.showError(failure); return }
            Library.shared.itemMoved(from: url, to: dest)
            registerUndo("Rename") { $0.performMoves({ [(dest, url)] }, name: "Rename") }
            pendingSelection = [dest.path]
            reload()
        }
    }

    func createFolder(named raw: String) {
        guard let dir = location.folderURL else { return }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { window?.showError("“\(raw)” is not a valid folder name."); return }
        let url = dir.appendingPathComponent(name, isDirectory: true)
        Task {
            let failure = await inBackground { () -> String? in
                if FileManager.default.fileExists(atPath: url.path) { return "A folder named “\(name)” already exists." }
                do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false) }
                catch { return error.localizedDescription }
                return nil
            }
            if let failure { window?.showError(failure); return }
            registerTrashUndo("New Folder", [url])
            pendingSelection = [url.path]
            reload()
        }
    }

    func createFile(named raw: String, template: URL? = nil) {
        guard let dir = location.folderURL else { return }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { window?.showError("“\(raw)” is not a valid file name."); return }
        Task {
            let (url, failure) = await inBackground { () -> (URL?, String?) in
                let url = FileNaming.unique(dir.appendingPathComponent(name), isDirectory: false, copy: false)
                do {
                    if let template { try FileManager.default.copyItem(at: template, to: url) }
                    else if !FileManager.default.createFile(atPath: url.path, contents: Data()) { throw CocoaError(.fileWriteUnknown) }
                } catch {
                    return (nil, error.localizedDescription)
                }
                return (url, nil)
            }
            if let failure { window?.showError(failure) }
            guard let url else { return }
            registerTrashUndo("New Document", [url])
            pendingSelection = [url.path]
            reload()
        }
    }

    func makeLinks(_ urls: [URL]) {
        guard let dir = location.folderURL else { return }
        Task {
            let (created, errors) = await inBackground { () -> ([URL], [String]) in
                var created: [URL] = [], errors: [String] = []
                for u in urls {
                    let link = FileNaming.unique(dir.appendingPathComponent("Link to \(u.lastPathComponent)"), isDirectory: true, copy: false)
                    do { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: u); created.append(link) }
                    catch { errors.append(error.localizedDescription) }
                }
                return (created, errors)
            }
            if !errors.isEmpty { window?.showError(errors.joined(separator: "\n")) }
            if !created.isEmpty {
                registerTrashUndo("Make Link", created)
                pendingSelection = Set(created.map(\.path))
                reload()
            }
        }
    }

    // MARK: Archives

    func compress(_ urls: [URL]) {
        guard let first = urls.first else { return }
        let dir = first.deletingLastPathComponent()
        // They are packed by name from inside `dir`, so items from other folders would be missed or swapped.
        guard urls.allSatisfy({ $0.deletingLastPathComponent().path == dir.path }) else {
            window?.showError("Compress items from one folder at a time.")
            return
        }
        run(FileOperation(.compress, urls, in: dir) { Self.pack(urls, in: dir, control: $0, counter: $1) }) { $0.showArchiveResult($1, "Compress") }
    }

    /// Selects what Compress or Extract made, and lets Undo remove it.
    private func showArchiveResult(_ op: FileOperation, _ name: String) {
        let made = op.completed.map(\.1)
        guard !made.isEmpty else { return }
        registerTrashUndo(name, made)
        if op.destination.path == location.folderURL?.path { pendingSelection = Set(made.map(\.path)) }
        reload()
    }

    private nonisolated static func pack(_ urls: [URL], in dir: URL, control: OperationControl, counter: ProgressCounter) -> TransferResult {
        // Naming it reads the disk too, so it's done here, off the main thread.
        let first = urls[0], fm = FileManager.default
        var isDir: ObjCBool = false
        fm.fileExists(atPath: first.path, isDirectory: &isDir)
        let base = urls.count == 1 ? (isDir.boolValue ? first.lastPathComponent : first.deletingPathExtension().lastPathComponent) : "Archive"
        // Build the archive in a private temporary folder, then move it into place. Moving never follows
        // a symlink and never replaces anything, so the archive can't be redirected.
        let sameVolume = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dir, create: true)
        // Some network shares can't host one; then use the user's own temporary folder.
        let fallback = fm.temporaryDirectory.appendingPathComponent("MacXplorer-\(UUID().uuidString)")
        guard let tmpDir = sameVolume ?? ((try? fm.createDirectory(at: fallback, withIntermediateDirectories: false,
                                                                 attributes: [.posixPermissions: 0o700])) != nil ? fallback : nil)
        else { return TransferResult(errors: ["Compression failed.\nCouldn’t create a temporary folder."]) }
        defer { try? fm.removeItem(at: tmpDir) }
        let tmp = tmpDir.appendingPathComponent(base + ".zip")

        // Both packers leave out what's in a folder they can't read and still report success; find doesn't.
        // ditto also waits forever for data from a named pipe and fails on a socket, so with one of those inside,
        // `zip` below packs even a single item.
        var r = Shell.run("/usr/bin/find", [], each: urls.map(\.path), ["(", "-type", "p", "-o", "-type", "s", ")"], control: control)
        guard r.status != 0 || TransferEngine.measure(urls, control: control, counter: counter) else { return TransferResult() }
        if r.status == 0 {
            counter.update { $0.preparing = false }
            if urls.count == 1 && r.output.isEmpty {
                // For a file, --keepParent would store the name of the folder it's in.
                r = ditto(first, to: tmp, isDir.boolValue ? ["--keepParent"] : [], control: control, counter: counter)
            } else {
                r = zip(urls.map(\.lastPathComponent), in: dir, to: tmp, control: control, counter: counter)
            }
        }
        if control.isCancelled && r.status != 0 { return TransferResult(stopped: true) }
        guard r.status == 0 else { return TransferResult(errors: ["Compression failed.\n\(r.output)"]) }
        // From the fallback folder this is a copy to the share, which takes a while and can be stopped too.
        var result = TransferEngine.run(sources: [tmp], dest: dir, move: true, control: control, counter: counter)
        result.stopped = result.pairs.isEmpty && control.isCancelled
        return result
    }

    /// Packs with ditto, which names each file and then its size: "copying file ./a ... ", "3000 bytes for ./a".
    private nonisolated static func ditto(_ source: URL, to archive: URL, _ options: [String], control: OperationControl,
                                          counter: ProgressCounter) -> Shell.Result {
        var packed: Int64 = 0
        return Shell.run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "-V"] + options + [source.path, archive.path], control: control,
                         onRead: { at in counter.update { $0.bytes = packed + at } }) { line in
            if line.hasPrefix("copying file "), line.hasSuffix(" ... ") {
                counter.update { $0.current = (String(line.dropFirst(13).dropLast(5)) as NSString).lastPathComponent }
            } else if let r = line.range(of: " bytes for "), let size = Int64(line[..<r.lowerBound]) {
                packed += size
                counter.update { $0.bytes = packed }
            } else {
                return [">>> Copying ", "copying symlink ", "linked "].contains { line.hasPrefix($0) }
            }
            return true
        }
    }

    /// Packs items of `dir`, leaving out named pipes and sockets. Only ditto keeps Finder tags and resource forks, but it
    /// takes one folder, so copies of the items are put in one. On an APFS disk those are clones, made at once and taking
    /// no space. Elsewhere they would be real copies that may not fit, so there zip packs the items, without the tags.
    /// shortcut: zip fails on a socket, so on those drives Compress stops with its message; filter them if someone needs it.
    private nonisolated static func zip(_ names: [String], in dir: URL, to archive: URL, control: OperationControl,
                                        counter: ProgressCounter) -> Shell.Result {
        let fm = FileManager.default
        let items = names.map { "./" + $0 }   // "./" keeps names that start with "-" (e.g. "-m") from being read as options
        let tmpDir = archive.deletingLastPathComponent()
        guard (try? dir.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true,
              Loader.sameVolume(dir, tmpDir) else {
            // -g adds to the archive; without it, every run after the first would copy the whole archive again.
            // It prints each file it has packed, without the size: "  adding: sub/a.txt (deflated 5%)".
            var packed: Int64 = 0
            return Shell.run("/usr/bin/zip", ["-r", "-y", "-g", archive.path], each: items, cwd: dir, control: control,
                             onRead: { at in counter.update { $0.bytes = packed + at } }) { line in
                guard line.hasPrefix("  adding: "), let end = line.range(of: " (", options: .backwards) else {
                    return line.hasSuffix("not found or empty")   // the archive, which it is about to make
                }
                let file = dir.appendingPathComponent(String(line[..<end.lowerBound].dropFirst(10)))
                var st = stat()
                if lstat(file.path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG { packed += st.st_size }
                counter.update { $0.bytes = packed; $0.current = file.lastPathComponent }
                return true
            }
        }
        let stage = tmpDir.appendingPathComponent("MacXplorer-\(UUID().uuidString)")
        do { try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return Shell.Result(status: -1, output: error.localizedDescription) }
        defer { discard(stage) }
        let copied = Shell.run("/bin/cp", ["-Rpc"], each: items, [stage.path], cwd: dir, control: control)
        guard copied.status == 0 else { return copied }
        _ = Shell.run("/usr/bin/find", [stage.path, "-type", "p", "-delete"])
        return ditto(stage, to: archive, [], control: control, counter: counter)
    }

    /// Deletes something the app itself made, also when what's in it is locked or read-only.
    private nonisolated static func discard(_ u: URL) {
        guard FileNaming.occupied(u.path), (try? FileManager.default.removeItem(at: u)) == nil else { return }
        _ = Shell.run("/usr/bin/chflags", ["-R", "nouchg", u.path])
        _ = Shell.run("/bin/chmod", ["-R", "u+rwX", u.path])
        try? FileManager.default.removeItem(at: u)
    }

    func extract(_ url: URL) {
        run(FileOperation(.extract, [url], in: url.deletingLastPathComponent()) { Self.unpack(url, control: $0, counter: $1) }) {
            $0.showArchiveResult($1, "Extract")
        }
    }

    /// Extracts to "name.partial", which gets its real name once it is complete, as copies do.
    private nonisolated static func unpack(_ url: URL, control: OperationControl, counter: ProgressCounter) -> TransferResult {
        let fm = FileManager.default, dir = url.deletingLastPathComponent(), kind = url.pathExtension.lowercased()
        var base = url
        while FileItem.archiveExtensions.contains(base.pathExtension.lowercased()) { base = base.deletingPathExtension() }
        // A lone compressed file ("log.txt.gz", not ".tar.gz") holds one file, not a folder; tar can't read it.
        let single = ["gz", "bz2", "xz"].contains(kind) && url.deletingPathExtension().pathExtension.lowercased() != "tar"
        let wanted = single ? url.deletingPathExtension() : dir.appendingPathComponent(base.lastPathComponent)
        let part = TransferEngine.partialName(wanted)
        var result = TransferResult()

        // Progress is how far it is in the archive, which a zip is read through twice.
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        counter.update { $0.totalBytes = kind == "zip" ? size * 2 : size; $0.preparing = false }
        func onRead(_ at: Int64) { counter.update { $0.bytes = min(at, size) } }
        let r: Shell.Result
        if single {
            r = Shell.run("/usr/bin/gzip", ["-dc", url.path], stdout: part, control: control, onRead: onRead)   // macOS gzip also reads bzip2 and xz
        } else {
            try? fm.createDirectory(at: part, withIntermediateDirectories: true)
            r = kind == "zip" ? Shell.run("/usr/bin/ditto", ["-x", "-k", url.path, part.path], control: control, onRead: onRead)
                : Shell.run("/usr/bin/tar", ["-xf", url.path, "-C", part.path], control: control, onRead: onRead)
        }
        // ditto doesn't notice that a file came out wrong; tar does, and is much faster at it than unzip. Not after a
        // failure: for a zip with a password, tar would wait for it in the Terminal the app was started from.
        if kind == "zip" && r.status == 0 {
            counter.update { $0.current = "Checking the extracted files…" }
            // Without a language, which an app from Finder doesn't have, tar garbles names like "æ.txt". `exec` makes tar
            // itself the program that Pause and Stop work on.
            let check = Shell.run("/bin/sh", ["-c", "export LC_ALL=en_US.UTF-8; exec /usr/bin/tar -xOf \"$0\" > /dev/null", url.path],
                                  control: control, onRead: { at in counter.update { $0.bytes = size + min(at, size) } })
            let wrong = check.output.components(separatedBy: "\n").filter { $0.contains("bad CRC") }
            if !wrong.isEmpty {
                result.errors = ["“\(url.lastPathComponent)” is damaged. It was extracted, but at least these files are wrong or incomplete:\n"
                    + wrong.map { $0.components(separatedBy: ": ZIP bad CRC")[0] }.joined(separator: "\n")]
            } else if check.status != 0 && !check.output.contains("Mac metadata") {
                // tar can give up before it names a file, also on good zips: those over 4 GB from older Macs. "Mac
                // metadata" is only a size limit of its own; it still checks the rest.
                result.errors = ["“\(url.lastPathComponent)” was extracted, but it couldn’t be checked completely. Some files may be wrong or incomplete."]
            }
        }
        if r.status == 0 && kind != "zip" { Quarantine.copy(from: url, to: part) }   // ditto already did
        if control.checkpoint() && r.status == 0 {
            do {
                let out = FileNaming.unique(wanted, isDirectory: !single, copy: false)
                try fm.moveItem(at: part, to: out)
                if !single { unwrapSingleFolder(out) }
                result.pairs = [(url, out)]
                return result
            } catch { result.errors = ["Extraction failed.\n\(error.localizedDescription)"] }
        } else {
            result.stopped = control.isCancelled
            result.errors = result.stopped ? [] : ["Extraction failed.\n\(r.output)"]
        }
        counter.update { $0.current = "Removing what was extracted…" }
        discard(part)
        if FileNaming.occupied(part.path) { result.errors.append("“\(part.lastPathComponent)” couldn’t be deleted completely. It is not a complete copy of what’s in the archive.") }
        return result
    }

    /// An archive that holds just one folder of its own name (most do) unpacks as that folder, not inside a second
    /// one: "proj/readme.txt", not "proj/proj/readme.txt". Anything else is left as it is: an app ("Foo.app" in
    /// "Foo") or a folder of another name would lose its name.
    nonisolated static func unwrapSingleFolder(_ out: URL) {
        let fm = FileManager.default
        guard let inside = try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil), inside.count == 1,
              let only = inside.first, only.lastPathComponent == out.lastPathComponent,
              (try? only.resourceValues(forKeys: [.fileResourceTypeKey]))?.fileResourceType == .directory
        else { return }
        let tmp = out.deletingLastPathComponent().appendingPathComponent(".MacXplorer-\(UUID().uuidString)")
        guard (try? fm.moveItem(at: out, to: tmp)) != nil else { return }
        if (try? fm.moveItem(at: tmp.appendingPathComponent(only.lastPathComponent), to: out)) != nil {
            _ = rmdir(tmp.path)
        } else {
            try? fm.moveItem(at: tmp, to: out)   // put it back as it was
        }
    }

    // MARK: Stars & bookmarks

    func toggleStar(_ urls: [URL]) { Library.shared.toggleStar(urls) }
    func toggleStarSelection() { toggleStar(Array(selection)) }

    func bookmarkCurrent() {
        guard let url = location.folderURL else { return }
        Library.shared.toggleBookmark(url)
        window?.showToast(Library.shared.isBookmarked(url) ? "“\(title)” added to bookmarks" : "“\(title)” removed from bookmarks", undo: false)
    }
}

/// The same moves the other way, last one first.
private func flipped(_ pairs: [(URL, URL)]) -> [(URL, URL)] { pairs.reversed().map { ($0.1, $0.0) } }

private extension URL {
    /// "sub/a.txt" for a.txt in the folder sub of `root`.
    func path(in root: URL) -> String {
        FileNaming.isAncestor(root.path, of: path) ? String(path.dropFirst(root.path == "/" ? 1 : root.path.count + 1)) : lastPathComponent
    }
}

/// What a move did, in this order, for its undo to do backwards.
private struct MoveStep {
    /// Items moved from (or from folders inside) `from` to the same place in `to`.
    struct Group { let from: URL, to: URL; var pairs: [(URL, URL)] }
    var madeFolders: [URL] = []                // outer ones first; to be removed again
    var first: [(URL, URL)] = []               // what had to make room: replaced items, to the Trash
    var groups: [Group] = []
    var removedFolders: [(URL, mode_t)] = []   // inner ones first
    var last: [(URL, URL)] = []                // replaced items, back from the Trash

    init() {}

    @MainActor init(_ op: FileOperation) {
        first = op.result.replaced
        removedFolders = op.result.removedFolders
        let sources = Set(op.sources.map(\.path)), to = op.destination.resolvingSymlinksInPath()
        // What was in a merged folder belongs to the folder that one was in.
        groups = Dictionary(grouping: op.completed) { from, _ in
            var u = from
            while !sources.contains(u.path) && u.path != "/" { u = u.deletingLastPathComponent() }
            return u.deletingLastPathComponent().path
        }.map { Group(from: URL(fileURLWithPath: $0, isDirectory: true), to: to, pairs: $1) }
    }
}

/// A move being undone or redone; `step` is complete once `task` is.
@MainActor private final class DoneMove {
    var step = MoveStep()
    var task: Task<Void, Never>?
}

/// Pairs (from → to) that an undo or redo of a move has finished moving so far.
/// For trash and undo moves, also their background work, which an undo of them waits for.
@MainActor private final class MovedPairs {
    var pairs: [(URL, URL)] = []
    var task: Task<Void, Never>?
}

/// The files directly in a folder that were written to where they are, which watching the folder itself doesn't tell.
/// macOS reports a write when the file is closed, and on a network drive only the writes made from this Mac.
private final class FileChanges {
    private let folder: String
    private let changed: @Sendable () -> Void
    private let filesChanged: @Sendable (Set<String>) -> Void

    init(folder: URL, changed: @escaping @Sendable () -> Void, filesChanged: @escaping @Sendable (Set<String>) -> Void) {
        // The path as macOS reports it: /private/tmp for /tmp, and with the capitals the folder really has.
        let real = realpath(folder.path, nil)
        self.folder = real.map { String(cString: $0) } ?? folder.path
        free(real)
        self.changed = changed
        self.filesChanged = filesChanged
    }

    /// At most one call a second. The stream keeps this object until it is released.
    func start(on queue: DispatchQueue) -> FSEventStreamRef? {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: { info in
            info.map { UnsafeRawPointer(Unmanaged<FileChanges>.fromOpaque($0).retain().toOpaque()) }
        }, release: { info in
            info.map { Unmanaged<FileChanges>.fromOpaque($0).release() }
        }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let paths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            Unmanaged<FileChanges>.fromOpaque(info).takeUnretainedValue().handle((0..<count).map { (String(cString: paths[$0]), Int(flags[$0])) })
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [folder] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               1, FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)) else { return nil }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        return stream
    }

    private func handle(_ events: [(path: String, flags: Int)]) {
        var names: Set<String> = []
        for (path, flags) in events {
            if path == folder {
                if flags & kFSEventStreamEventFlagMustScanSubDirs != 0 { changed() }   // too much at once: events were dropped
            } else if flags & (kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemInodeMetaMod) != 0,
                      (path as NSString).deletingLastPathComponent == folder {   // events come from subfolders too
                names.insert((path as NSString).lastPathComponent)
            }
        }
        if !names.isEmpty { filesChanged(names) }
    }
}
