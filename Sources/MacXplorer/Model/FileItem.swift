import Foundation
import AppKit
import CoreServices
import UniformTypeIdentifiers
import os

// MARK: - File item

struct FileItem: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let isPackage: Bool
    let isHidden: Bool
    let isSymlink: Bool
    let size: Int64?
    let modified: Date?
    let created: Date?
    let contentType: UTType?
    let kind: String
    var childCount: Int?
    var lastUsed: Date?

    var id: URL { url }

    static func == (l: FileItem, r: FileItem) -> Bool {
        l.url == r.url && l.modified == r.modified && l.size == r.size && l.childCount == r.childCount && l.lastUsed == r.lastUsed
    }
    func hash(into h: inout Hasher) { h.combine(url) }

    static let resourceKeys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey,
        .fileSizeKey, .contentModificationDateKey, .creationDateKey, .contentTypeKey,
    ]

    init?(url: URL, countChildren: Bool = false) {
        guard let v = try? url.resourceValues(forKeys: Set(Self.resourceKeys)) else { return nil }
        self.url = url
        name = url.lastPathComponent
        var dir = v.isDirectory ?? false
        var pkg = v.isPackage ?? false
        var type = v.contentType
        let link = v.isSymbolicLink ?? false
        if link, let rv = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey]) {
            dir = rv.isDirectory ?? false
            pkg = rv.isPackage ?? false
            type = rv.contentType ?? type
        }
        isPackage = pkg
        isDirectory = dir && !pkg
        isSymlink = link
        isHidden = (v.isHidden ?? false) || name.hasPrefix(".")
        size = isDirectory ? nil : v.fileSize.map(Int64.init)
        modified = v.contentModificationDate
        created = v.creationDate
        contentType = type
        kind = isDirectory ? "Folder" : (type?.localizedDescription ?? "Document")
        if countChildren && isDirectory {
            childCount = Self.childCount(url)
        }
    }

    var sortSize: Int64 { isDirectory ? Int64(childCount ?? 0) : (size ?? 0) }
    var sortDate: Date { modified ?? .distantPast }

    var sizeDescription: String {
        if isDirectory {
            guard let c = childCount else { return "—" }
            return c == 1 ? "1 item" : "\(c) items"
        }
        return size.map { Fmt.bytes($0) } ?? "—"
    }

    var wantsThumbnail: Bool {
        guard let t = contentType else { return false }
        return t.conforms(to: .image) || t.conforms(to: .movie) || t.conforms(to: .pdf)
    }

    var isArchive: Bool {
        // macOS counts .dmg as an archive, but disk images are mounted, not extracted (tar can't read them).
        if contentType?.conforms(to: .diskImage) == true { return false }
        if contentType?.conforms(to: .archive) == true { return true }
        return Self.archiveExtensions.contains(url.pathExtension.lowercased())
    }

    /// Extensions Extract Here knows; also stripped from the archive's name to name what it extracts to.
    static let archiveExtensions: Set<String> = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "tbz", "txz"]

    /// Items in a folder, leaving out hidden ones. Nil if it can't be read.
    static func childCount(_ url: URL) -> Int? {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.filter { !$0.hasPrefix(".") }.count
    }

    var parentDisplay: String {
        (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
    }
}

// MARK: - Locations

enum Location: Hashable, Sendable {
    case folder(URL)
    case recent
    case starred
    case otherLocations

    static let homeURL = FileManager.default.homeDirectoryForCurrentUser
    static var trashURL: URL { homeURL.appendingPathComponent(".Trash") }
    static var home: Location { .folder(homeURL) }
    static var trash: Location { .folder(trashURL) }
    static func place(_ name: String) -> Location { .folder(homeURL.appendingPathComponent(name)) }

    var folderURL: URL? {
        if case .folder(let u) = self { return u }
        return nil
    }

    /// The real folder behind a link to one. Listing or searching a link itself fails, and one path per folder
    /// lets a move tell that its source and destination are the same. Reads every folder on the path: keep it off
    /// the main thread, since on a share each read waits on the server.
    var resolvingLinks: Location { folderURL.map { .folder($0.resolvingSymlinksInPath()) } ?? self }

    var isTrash: Bool { folderURL?.path == Location.trashURL.path }

    /// Whether an item is directly in the Trash, the home folder's or another drive's.
    static func inTrash(_ item: URL) -> Bool {
        let folder = item.deletingLastPathComponent().path
        return folder == trashURL.path || folder.hasSuffix("/" + trashOnDrive)
    }
    static let trashOnDrive = ".Trashes/\(getuid())"

    var title: String {
        switch self {
        case .recent: return "Recent"
        case .starred: return "Starred"
        case .otherLocations: return "Other Locations"
        case .folder(let u):
            if u.path == Location.homeURL.path { return "Home" }
            if isTrash { return "Trash" }
            return Self.displayName(u)
        }
    }

    /// Finder's name for a folder (localized names such as “Downloads”), asked once per path.
    /// Folders on slow drives use their plain name, since asking can block while a copy is running.
    private static let names = OSAllocatedUnfairLock(initialState: [String: String]())

    static func displayName(_ u: URL) -> String {
        let p = u.path
        if IconCache.isSlowPath(p) { return u.lastPathComponent }
        if let n = names.withLock({ $0[p] }) { return n }
        let n = FileManager.default.displayName(atPath: p)
        names.withLock { $0[p] = n }
        return n
    }

    var systemImage: String {
        switch self {
        case .recent: return "clock"
        case .starred: return "star"
        case .otherLocations: return "plus"
        case .folder(let u):
            if u.path == Location.homeURL.path { return "house" }
            if isTrash { return "trash" }
            if u.path == "/" { return "internaldrive" }
            return "folder"
        }
    }

    static func == (a: Location, b: Location) -> Bool {
        switch (a, b) {
        case let (.folder(x), .folder(y)): return x.path == y.path
        case (.recent, .recent), (.starred, .starred), (.otherLocations, .otherLocations): return true
        default: return false
        }
    }

    func hash(into h: inout Hasher) {
        switch self {
        case .folder(let u): h.combine(0); h.combine(u.path)
        case .recent: h.combine(1)
        case .starred: h.combine(2)
        case .otherLocations: h.combine(3)
        }
    }
}

// MARK: - View / sort / search options

enum ViewMode: String, Hashable { case list, grid }

enum SortKey: String, CaseIterable, Identifiable {
    case name, size, type, modified
    var id: Self { self }
    var title: String {
        switch self {
        case .name: return "Name"
        case .size: return "Size"
        case .type: return "Type"
        case .modified: return "Last Modified"
        }
    }
}

enum SearchKind: String, CaseIterable, Identifiable {
    case any, folders, documents, images, audio, video, archives
    var id: Self { self }
    var title: String {
        switch self {
        case .any: return "Anything"
        case .folders: return "Folders"
        case .documents: return "Documents"
        case .images: return "Pictures"
        case .audio: return "Music"
        case .video: return "Videos"
        case .archives: return "Archives"
        }
    }
    func matches(_ i: FileItem) -> Bool {
        switch self {
        case .any: return true
        case .folders: return i.isDirectory
        default: break
        }
        guard !i.isDirectory, let t = i.contentType else { return false }
        switch self {
        case .documents:
            return [UTType.text, .pdf, .presentation, .spreadsheet, .rtf, .compositeContent].contains { t.conforms(to: $0) }
        case .images: return t.conforms(to: .image)
        case .audio: return t.conforms(to: .audio)
        case .video: return t.conforms(to: .movie)
        case .archives: return i.isArchive
        default: return true
        }
    }
}

// MARK: - Formatting

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func date(_ d: Date?) -> String {
        guard let d else { return "—" }
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if cal.isDate(d, equalTo: .now, toGranularity: .year) {
            return d.formatted(.dateTime.day().month(.abbreviated))
        }
        return d.formatted(.dateTime.day().month(.abbreviated).year())
    }

    static func longDate(_ d: Date?) -> String {
        guard let d else { return "—" }
        return d.formatted(date: .long, time: .shortened)
    }
}

// MARK: - Naming

enum FileNaming {
    /// True if anything is at `path`, including a symlink whose target is missing.
    /// (`fileExists` follows links, so a broken link would look free and writing there would follow it.)
    static func occupied(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// Returns a URL that does not exist yet and isn't in `taken` (paths already promised to other items).
    /// `copy` uses GNOME's "name (copy).ext" style.
    static func unique(_ url: URL, isDirectory: Bool, copy: Bool, taken: Set<String> = []) -> URL {
        func free(_ u: URL) -> Bool { !taken.contains(u.path) && !occupied(u.path) }
        if free(url) { return url }
        let dir = url.deletingLastPathComponent()
        let ext = isDirectory ? "" : url.pathExtension
        let base = ext.isEmpty ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        var i = 1
        while true {
            let suffix = copy ? (i == 1 ? " (copy)" : " (copy \(i))") : " (\(i + 1))"
            let candidate = dir.appendingPathComponent(base + suffix + (ext.isEmpty ? "" : "." + ext))
            if free(candidate) { return candidate }
            i += 1
        }
    }

    /// The ending that says what kind of file it is, "tar.gz" as one. Empty for the "2" of "Report 1.2".
    static func kind(_ name: String) -> String {
        let ext = (name as NSString).pathExtension
        guard !ext.allSatisfy(\.isNumber) else { return "" }
        return ((name as NSString).deletingPathExtension as NSString).pathExtension.lowercased() == "tar" ? String(name.suffix(ext.count + 4)) : ext
    }

    static func isAncestor(_ a: String, of b: String) -> Bool {
        if a == b { return true }
        let prefix = a.hasSuffix("/") ? a : a + "/"
        return b.hasPrefix(prefix)
    }
}

/// Which file is at a path, as far as Undo needs to know: creation time, and disk and file number.
/// Read without following a link.
struct FileIdentity: Hashable, Sendable {
    let device: Int64, file: UInt64, createdSec: Int, createdNsec: Int

    init?(_ url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        device = Int64(st.st_dev); file = st.st_ino
        createdSec = st.st_birthtimespec.tv_sec; createdNsec = st.st_birthtimespec.tv_nsec
    }

    /// The same file: the same creation time, which survives edits, renames, a network share mounted again and
    /// apps that save by replacing the file, while a different file put at the path later was created later.
    /// The disk and file number only where the disk keeps no creation time: FAT drives give a new file at the
    /// same path the old one's number.
    func isSame(as o: FileIdentity) -> Bool {
        if createdSec != 0 || o.createdSec != 0 { return createdSec == o.createdSec && createdNsec == o.createdNsec }
        return device == o.device && file == o.file
    }

    /// Those of `urls` that still hold the file recorded for them in `ids`.
    static func unchanged(_ urls: [URL], _ ids: [FileIdentity?]) -> [URL] {
        zip(urls, ids).filter { url, id in id.map { FileIdentity(url)?.isSame(as: $0) ?? false } ?? false }.map(\.0)
    }
}

// MARK: - Shell

enum Shell {
    struct Result { let status: Int32; let output: String }

    /// Runs the program for 500 of `items` at a time, each time with `args` before them and `after` behind them, until one
    /// run fails. macOS refuses a longer list: over 4,096 arguments crash the app, and over 1 MB doesn't start.
    static func run(_ path: String, _ args: [String], each items: [String], _ after: [String] = [], cwd: URL? = nil,
                    control: OperationControl? = nil, onRead: ((Int64) -> Void)? = nil, isProgress: ((String) -> Bool)? = nil) -> Result {
        var output = ""
        for i in stride(from: 0, to: items.count, by: 500) {
            let r = run(path, args + items[i..<min(i + 500, items.count)] + after, cwd: cwd,
                        control: control, onRead: onRead, isProgress: isProgress)
            output += r.output
            if r.status != 0 { return Result(status: r.status, output: output) }
        }
        return Result(status: 0, output: output)
    }

    /// With `stdout`, the program's output is written to that new file and only its errors are returned.
    /// With `control`, Pause and Stop work on the program; a stopped one gives a failed result. `onRead` is then told how far
    /// it is in the file it's reading, and `isProgress` gets each line it prints and says whether to leave it out of the output.
    static func run(_ path: String, _ args: [String], cwd: URL? = nil, stdout file: URL? = nil,
                    control: OperationControl? = nil, onRead: ((Int64) -> Void)? = nil, isProgress: ((String) -> Bool)? = nil) -> Result {
        guard control?.checkpoint() ?? true else { return Result(status: -1, output: "") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        let pipe = Pipe()
        var out: FileHandle?
        if let file {
            guard FileManager.default.createFile(atPath: file.path, contents: nil),
                  let h = try? FileHandle(forWritingTo: file) else {
                return Result(status: -1, output: "Couldn’t create “\(file.lastPathComponent)”.")
            }
            out = h
        }
        defer { try? out?.close() }
        p.standardOutput = out ?? pipe
        p.standardError = pipe
        do { try p.run() } catch { return Result(status: -1, output: error.localizedDescription) }
        let data = control.map { follow(p, pipe.fileHandleForReading.fileDescriptor, $0, onRead, isProgress) }
            ?? pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Result(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    /// Reads what `p` prints until it ends, looking at `control` ten times a second.
    private static func follow(_ p: Process, _ fd: Int32, _ control: OperationControl,
                               _ onRead: ((Int64) -> Void)?, _ isProgress: ((String) -> Bool)?) -> Data {
        var output = Data(), line = Data(), looked = Date.distantPast
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&ready, 1, 100) > 0 {
                let n = read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return output + line }
                guard let isProgress else { output.append(contentsOf: buffer[..<n]); continue }
                line.append(contentsOf: buffer[..<n])
                let parts = line.split(separator: 10, omittingEmptySubsequences: false)
                for l in parts.dropLast() where !isProgress(String(decoding: l, as: UTF8.self)) { output += l + [10] }
                line = Data(parts.last ?? Data())
            }
            guard Date().timeIntervalSince(looked) > 0.1 else { continue }
            looked = Date()
            if control.isPaused {
                p.suspend()
                _ = control.checkpoint()
                p.resume()
            }
            if control.isCancelled { p.terminate() }
            else if let onRead, let at = readOffset(p.processIdentifier) { onRead(at) }
        }
    }

    /// How far the program is in the file it has open for reading only, or nil if there is none now. Its progress inside one
    /// big file, which ditto, tar, zip and gzip don't print.
    private static func readOffset(_ pid: pid_t) -> Int64? {
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: 64)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let used = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride)))
        return fds.prefix(max(used, 0) / stride).compactMap { fd -> Int64? in
            var info = vnode_fdinfo()
            guard fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE),
                  proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEINFO, &info, Int32(MemoryLayout<vnode_fdinfo>.size)) > 0,
                  info.pfi.fi_openflags & UInt32(FWRITE) == 0, info.pvi.vi_stat.vst_mode & S_IFMT == S_IFREG else { return nil }
            return Int64(info.pfi.fi_offset)
        }.max()
    }
}

// MARK: - Download mark

enum Quarantine {
    /// Gives everything extracted to `root` the "downloaded" mark its archive has, so macOS still checks an app in
    /// it before its first run. ditto does this for zip files; tar and gzip don't.
    static func copy(from archive: URL, to root: URL) {
        let name = "com.apple.quarantine"
        var value = [UInt8](repeating: 0, count: 1024)
        let size = getxattr(archive.path, name, &value, value.count, 0, 0)
        guard size > 0 else { return }
        func mark(_ path: String) {
            // Never through a link, which may point outside `root`.
            if setxattr(path, name, value, size, 0, XATTR_NOFOLLOW) == 0 || errno != EACCES { return }
            // Read-only items, common in archives, take the mark only while writable.
            var st = stat()
            guard lstat(path, &st) == 0, lchmod(path, (st.st_mode & 0o7777) | S_IWUSR) == 0 else { return }
            setxattr(path, name, value, size, 0, XATTR_NOFOLLOW)
            lchmod(path, st.st_mode & 0o7777)
        }
        mark(root.path)
        guard let inside = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
        while let u = inside.nextObject() as? URL { mark(u.path) }
    }
}

// MARK: - Loading (runs off the main thread)

enum Loader {
    static func list(_ dir: URL, countChildren: Bool) throws -> [FileItem] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: FileItem.resourceKeys, options: [])
        return urls.compactMap { FileItem(url: $0, countChildren: countChildren) }
    }

    /// The home folder's Trash and those of the other drives, like Finder's. Not of network drives: one that stopped
    /// answering would keep the whole Trash from opening.
    /// shortcut: only the home folder's is watched for changes by other apps; watch the others if Reload becomes a nuisance.
    static func trash() throws -> [FileItem] {
        let home = try list(Location.trashURL, countChildren: false)
        let drives = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: [.skipHiddenVolumes]) ?? []
        return home + trashed(on: drives.filter { $0.path != "/" && (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true })
    }

    static func trashed(on drives: [URL]) -> [FileItem] {
        drives.flatMap { (try? list($0.appendingPathComponent(Location.trashOnDrive, isDirectory: true), countChildren: false)) ?? [] }
    }

    static func recent() -> [FileItem] {
        let home = Location.homeURL.path
        let r = Shell.run("/usr/bin/mdfind", [
            "-onlyin", home, "-attr", "kMDItemLastUsedDate",
            "kMDItemLastUsedDate >= $time.today(-30) && kMDItemContentTypeTree != public.folder",
        ])
        return recentPaths(r.output, home: home, limit: 200).compactMap { path, date in
            var item = FileItem(url: URL(fileURLWithPath: path))
            item?.lastUsed = date
            return item
        }
    }

    /// The newest of `mdfind -attr kMDItemLastUsedDate` lines ("<path>   kMDItemLastUsedDate = 2026-11-21 23:01:06 +0000").
    /// Leaves out hidden items, what is in node_modules folders and ~/Library, apart from the iCloud Drive and
    /// cloud storage (OneDrive, Dropbox…) folders kept there.
    static func recentPaths(_ output: String, home: String, limit: Int) -> [(String, Date)] {
        let marker = "   kMDItemLastUsedDate = ", library = home + "/Library/"
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        var found: [(String, Date)] = []
        for line in output.split(separator: "\n") {
            guard let m = line.range(of: marker, options: .backwards), let date = dates.date(from: String(line[m.upperBound...]))
            else { continue }
            let path = String(line[..<m.lowerBound])
            guard path.hasPrefix("/"), !path.contains("/."), !path.contains("/node_modules/") else { continue }
            if path.hasPrefix(library) && !path.hasPrefix(library + "Mobile Documents/") && !path.hasPrefix(library + "CloudStorage/") {
                continue
            }
            found.append((path, date))
        }
        return Array(found.sorted { $0.1 > $1.1 }.prefix(limit))
    }

    /// Where a search stops, so that a word found everywhere doesn't fill the memory.
    static func searchLimit(fullText: Bool) -> Int { fullText ? 1000 : 2000 }

    static func search(root: URL, query: String, showHidden: Bool, fullText: Bool,
                       isCancelled: () -> Bool) -> [FileItem] {
        var out: [FileItem] = []
        let limit = searchLimit(fullText: fullText)
        if fullText {
            // mdfind reads a query starting with "-" as an option and finds nothing. Spotlight ignores the dash in
            // words anyway, so "-verbose" searches for "verbose"; a dash later on still leaves a word out.
            let words = String(query.drop { $0 == "-" || $0 == " " })
            guard !words.isEmpty else { return [] }
            let r = Shell.run("/usr/bin/mdfind", ["-onlyin", root.path, words])
            for line in r.output.split(separator: "\n") where line.hasPrefix("/") {
                if isCancelled() || out.count >= limit { break }
                guard let i = FileItem(url: URL(fileURLWithPath: String(line))) else { continue }
                if !showHidden && i.isHidden { continue }
                out.append(i)
            }
            return out
        }
        var opts: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if !showHidden { opts.insert(.skipsHiddenFiles) }
        guard let e = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: FileItem.resourceKeys,
            options: opts, errorHandler: { _, _ in true })
        else { return [] }
        let terms = query.split(separator: " ").map(String.init)
        while let u = e.nextObject() as? URL {
            if isCancelled() || out.count >= limit { break }
            let name = u.lastPathComponent
            if terms.allSatisfy({ name.localizedStandardContains($0) }), let i = FileItem(url: u) {
                out.append(i)
            }
        }
        return out
    }

    static func folderStats(_ url: URL, isCancelled: () -> Bool) -> (bytes: Int64, items: Int) {
        guard let e = FileManager.default.enumerator(
            at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [], errorHandler: { _, _ in true })
        else { return (0, 0) }
        var total: Int64 = 0
        var count = 0
        while let u = e.nextObject() as? URL {
            if isCancelled() { break }
            count += 1
            if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return (total, count)
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let va = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let vb = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        guard let va, let vb else { return false }
        return va.isEqual(vb)
    }
}

// MARK: - Background work

/// Runs `work` off the main thread and passes on a cancel of the calling task, which a plain `Task.detached` doesn't:
/// the work sees it through `Task.isCancelled`.
func inBackground<T: Sendable>(priority: TaskPriority = .userInitiated, _ work: @escaping @Sendable () -> T) async -> T {
    let task = Task.detached(priority: priority, operation: work)
    return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
}

extension NSItemProvider {
    func fileURL() async -> URL? {
        await withCheckedContinuation { c in
            _ = self.loadObject(ofClass: URL.self) { url, _ in c.resume(returning: url) }
        }
    }
}

extension Array where Element == NSItemProvider {
    func fileURLs() async -> [URL] {
        var r: [URL] = []
        for p in self { if let u = await p.fileURL() { r.append(u) } }
        return r
    }
}
