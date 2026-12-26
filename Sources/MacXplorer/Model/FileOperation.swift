import Foundation
import AppKit
import Darwin
import Observation

// MARK: - Thread-safe controls shared with the worker

/// Pause / resume / cancel flags. The worker calls `checkpoint()` between chunks.
final class OperationControl: @unchecked Sendable {
    private let cond = NSCondition()
    private var paused = false
    private var cancelled = false

    var isCancelled: Bool {
        cond.lock(); defer { cond.unlock() }
        return cancelled
    }

    var isPaused: Bool {
        cond.lock(); defer { cond.unlock() }
        return paused
    }

    func pause() { cond.lock(); paused = true; cond.unlock() }

    func resume() {
        cond.lock(); paused = false; cond.broadcast(); cond.unlock()
    }

    func cancel() {
        cond.lock(); cancelled = true; paused = false; cond.broadcast(); cond.unlock()
    }

    /// Blocks while paused. Returns false once the operation has been cancelled.
    func checkpoint() -> Bool {
        cond.lock()
        while paused && !cancelled { cond.wait() }
        let ok = !cancelled
        cond.unlock()
        return ok
    }
}

/// Progress counters written by the worker and sampled by the UI a few times a second.
final class ProgressCounter: @unchecked Sendable {
    struct Snapshot {
        var bytes: Int64 = 0
        var files = 0
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var current = ""
        var preparing = true
    }

    private let lock = NSLock()
    private var s = Snapshot()

    func update(_ f: (inout Snapshot) -> Void) {
        lock.lock(); f(&s); lock.unlock()
    }

    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return s
    }
}

// MARK: - Copy engine (runs off the main thread)

struct TransferResult: Sendable {
    var pairs: [(URL, URL)] = []
    var errors: [String] = []
    var stopped = false   // by Stop, before every item was done
    var skipped = 0       // left out because the user chose Skip
    var merged = false    // a folder went into an existing one, so `pairs` holds what was in it
    var replaced: [(URL, URL)] = []            // what a new item took the place of, and where that is in the Trash
    var removedFolders: [(URL, mode_t)] = []   // left empty by merging them in a move; inner ones first
}

/// An item that is to go where there already is one with its name.
struct Clash: Sendable {
    let source: URL, existing: URL
    let aboutSource: String, aboutExisting: String
    let existingIsFolder: Bool
    let canMerge: Bool
    let canReplace: Bool   // not when the existing item is, or holds, something being copied or moved
    let deletes: Bool      // no Trash on that drive, so Replace deletes the existing item for good
    let more: Bool         // others may follow
}

enum ClashAnswer: Sendable { case merge, replace, keepBoth, skip, stop }
/// Called on the worker, which waits for the answer. `forAll`: also for later clashes of the same kind.
typealias ClashResolver = @Sendable (Clash) -> (answer: ClashAnswer, forAll: Bool)

enum TransferEngine {
    private enum Kind { case dir, file(Int64), link(String) }
    private struct Entry { let rel: String; let kind: Kind }
    private struct Item { let src: URL; var target: URL; let plainFolder: Bool; let rename: Bool; let replaces: Old?; let entries: [Entry] }
    /// The item Replace was chosen for.
    private struct Old { let id: FileIdentity; let deletes: Bool }
    private enum Outcome { case done, cancelled, failed(String) }
    /// Size and modified date, to tell whether a file was saved again since it was copied.
    private struct Stamp: Equatable {
        let size: Int64, sec: Int, nsec: Int
        init?(_ path: String) {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            size = st.st_size; sec = st.st_mtimespec.tv_sec; nsec = st.st_mtimespec.tv_nsec
        }
    }

    private static let chunk = 1 << 20   // 1 MB: small enough that pause/stop react quickly on slow networks
    /// Testing aid (debug builds only): MACXPLORER_THROTTLE=<bytes per second> simulates a slow network share.
    #if DEBUG
    private static let throttle: Double = Double(ProcessInfo.processInfo.environment["MACXPLORER_THROTTLE"] ?? "") ?? 0
    #else
    private static let throttle: Double = 0
    #endif

    /// `names` gives the name a source should get in `dest` where that isn't its own: undoing a move brings back the old one,
    /// which can be in a folder inside `dest`: "sub/a.txt". Without `resolve`, an item whose name is taken gets a free one.
    /// All questions come before anything is copied. Tests pass their own `fm`.
    static func run(sources: [URL], dest: URL, move: Bool, names: [URL: String] = [:], resolve: ClashResolver? = nil,
                    fm: FileManager = .default, control: OperationControl, counter: ProgressCounter) -> TransferResult {
        // The real folder, so the checks below see a link to the source's own folder as that folder: a tab opened
        // through a link shows the link's path until the folder has loaded.
        let dest = dest.resolvingSymlinksInPath()
        var result = TransferResult()
        var items: [Item] = []
        var planned = Set<String>()   // nothing is written while planning, so same-named sources would pick one name
        func freeName(_ wanted: URL, plainFolder: Bool) -> URL {
            let u = FileNaming.unique(wanted, isDirectory: plainFolder, copy: !move, taken: planned)
            planned.insert(u.path)
            return u
        }

        var claimed = Set<String>()   // lowercased paths being replaced or merged into: "A.txt" and "a.txt" can be one file
        var remembered: [[Bool]: ClashAnswer] = [:]
        var hasTrash: [Int64: Bool] = [:]   // by disk
        var sourceIDs: Set<FileIdentity>?
        /// What to do with `src`, which is to become `wanted`. Keep Both if that is free or can't be anything else.
        func answer(_ src: URL, _ wanted: URL, plainFolder: Bool, inMerge: Bool) -> (ClashAnswer, Old?) {
            guard let resolve, !planned.contains(wanted.path), !claimed.contains(wanted.path.lowercased()),
                  let there = FileIdentity(wanted), there != FileIdentity(src) else { return (.keepBoth, nil) }
            let v = try? wanted.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])   // of a link, not what it points to
            let folderThere = v?.isDirectory == true && v?.isPackage != true
            let ids = sourceIDs ?? identities(sources)
            sourceIDs = ids
            let canReplace = !ids.contains(there), canMerge = canReplace && plainFolder && folderThere
            if inMerge && canMerge { return (.merge, nil) }
            var deletes = false
            if canReplace {
                deletes = !(hasTrash[there.device] ?? trashWorks(in: wanted.deletingLastPathComponent(), fm))
                hasTrash[there.device] = !deletes
            }
            let kind = [canMerge, canReplace, folderThere, deletes]
            var answer = remembered[kind]
            if answer == nil {
                let r = resolve(Clash(source: src, existing: wanted, aboutSource: about(src), aboutExisting: about(wanted),
                                      existingIsFolder: folderThere, canMerge: canMerge, canReplace: canReplace,
                                      deletes: deletes, more: inMerge || sources.count > 1))
                answer = r.answer
                if r.forAll { remembered[kind] = r.answer }
            }
            switch answer {
            case .replace? where canReplace: return (.replace, Old(id: there, deletes: deletes))
            case .merge? where !canMerge, .replace?, nil: return (.keepBoth, nil)
            case let a?: return (a, nil)
            }
        }

        /// Plans `src` to become `wanted`; when merging folders, each item in it by itself. Returns false once stopped.
        var emptied: [URL] = []   // merged folders, inner ones first
        func plan(_ src: URL, as wanted: URL, inMerge: Bool) -> Bool {
            guard control.checkpoint() else { return false }
            let values = try? src.resourceValues(forKeys: [.fileResourceTypeKey, .isPackageKey])
            let type = values?.fileResourceType
            let isLink = type == .symbolicLink
            var isDir: ObjCBool = false
            guard isLink || fm.fileExists(atPath: src.path, isDirectory: &isDir) else {
                result.errors.append("“\(src.lastPathComponent)” no longer exists.")
                return true
            }
            // An app, or a document that is really a folder, keeps its ending like a file: "Foo (copy).app".
            let plainFolder = isDir.boolValue && !isLink && values?.isPackage != true
            let rename = move && Loader.sameVolume(src, dest)
            // A pipe or socket has no data to copy, and reading one waits for a writer, maybe forever. (Renaming
            // it is fine.) Inside folders they are skipped.
            if !rename, let type, [.namedPipe, .socket, .characterSpecial, .blockSpecial].contains(type) {
                result.errors.append("“\(src.lastPathComponent)” is a special file, such as a pipe or socket, and can’t be copied.")
                return true
            }
            counter.update { $0.current = src.lastPathComponent }
            let target: URL
            let (choice, old) = answer(src, wanted, plainFolder: plainFolder, inMerge: inMerge)
            switch choice {
            case .stop:
                control.cancel()
                return false
            case .skip:
                result.skipped += 1
                return true
            case .merge:
                result.merged = true
                claimed.insert(wanted.path.lowercased())   // replacing it for a later source would take what was merged into it
                do {
                    // Finder's view settings: the existing folder keeps its own.
                    for name in try fm.contentsOfDirectory(atPath: src.path).sorted() where name != ".DS_Store" {
                        guard plan(src.appendingPathComponent(name), as: wanted.appendingPathComponent(name), inMerge: true) else { return false }
                    }
                    emptied.append(src)
                } catch {
                    result.errors.append("Couldn’t read “\(src.lastPathComponent)”, so it wasn’t \(move ? "moved" : "copied"): \(error.localizedDescription)")
                }
                return true
            case .replace:
                target = wanted
                claimed.insert(wanted.path.lowercased())
            case .keepBoth:
                target = freeName(wanted, plainFolder: plainFolder)
            }

            if rename {
                items.append(Item(src: src, target: target, plainFolder: plainFolder, rename: true, replaces: old, entries: []))
                counter.update { $0.totalFiles += 1 }
                return true
            }
            guard let entries = enumerate(src, isDir: isDir.boolValue, isLink: isLink, control: control, counter: counter,
                                          errors: &result.errors) else { return false }
            items.append(Item(src: src, target: target, plainFolder: plainFolder, rename: false, replaces: old, entries: entries))
            return true
        }

        // 1. Plan: resolve target names and walk folders so we know the total size up front.
        for src in sources {
            let wanted = dest.appendingPathComponent(names[src] ?? src.lastPathComponent)
            if src.path == dest.path { continue }
            if move && src.deletingLastPathComponent().path == wanted.deletingLastPathComponent().path { continue }
            if FileNaming.isAncestor(src.path, of: dest.path) {
                result.errors.append("You cannot \(move ? "move" : "copy") “\(src.lastPathComponent)” into itself.")
                continue
            }
            guard plan(src, as: wanted, inMerge: false) else { return result }
        }
        if let shortage = shortage(items, dest) {
            result.errors.append(shortage)
            return result
        }
        counter.update { $0.preparing = false }

        // 2. Execute, one top-level item at a time. Each is copied as "name.partial" and gets its real name only once it is
        // complete and saved on the drive, so a crash or a lost drive never leaves a broken file that looks finished.
        typealias Copy = (item: Item, stamps: [String: Stamp], skipped: [String: String])
        var copied: [Copy] = []   // for a move: originals to delete
        var pending: [(copy: Copy, target: URL)] = []   // complete, but still "name.partial"
        var unsaved = false   // clones have no data of their own to wait for
        var lastNaming = Date.distantPast
        func namePending() {
            guard !pending.isEmpty else { return }
            defer { pending = []; unsaved = false; lastNaming = Date() }
            if unsaved {
                counter.update { $0.current = savingText }
                do { try flush(dest) } catch {
                    result.errors += pending.map { "“\($0.copy.item.src.lastPathComponent)” may not have been saved completely, so its copy is still called “\($0.copy.item.target.lastPathComponent)”. The original was kept. \(error.localizedDescription)" }
                    return
                }
            }
            for (copy, target) in pending {
                var copy = copy
                do {
                    copy.item.target = try replacing(copy.item.replaces, at: target, fm, &result) {
                        try finalName(copy.item, target) { freeName(target, plainFolder: copy.item.plainFolder) }
                    }
                    if move { copied.append(copy) } else { result.pairs.append((copy.item.src, copy.item.target)) }
                } catch {
                    result.errors.append("The copy of “\(copy.item.src.lastPathComponent)” is complete, but couldn’t be renamed and is still called “\(copy.item.target.lastPathComponent)”. The original was kept. \(error.localizedDescription)")
                }
            }
        }
        copying: for item in items {
            guard control.checkpoint() else { result.stopped = true; break }
            counter.update { $0.current = item.src.lastPathComponent }
            if item.rename {
                do {
                    _ = try replacing(item.replaces, at: item.target, fm, &result) {
                        // Restoring from the Trash: the folder it was in can be gone.
                        if !names.isEmpty { try fm.createDirectory(at: item.target.deletingLastPathComponent(), withIntermediateDirectories: true) }
                        try fm.moveItem(at: item.src, to: item.target)
                        return item.target
                    }
                    result.pairs.append((item.src, item.target))
                    counter.update { $0.files += 1 }
                } catch {
                    result.errors.append("\(item.src.lastPathComponent): \(error.localizedDescription)")
                }
                continue
            }
            var item = item
            let target = item.target
            item.target = partialName(target)
            var stamps: [String: Stamp]? = move ? [:] : nil
            var skipped: [String: String] = [:]
            switch copyTree(item, stamps: &stamps, skipped: &skipped, unsaved: &unsaved, control: control, counter: counter) {
            case .done:
                result.errors += skipped.values.filter { !$0.isEmpty }.sorted()
                pending.append(((item, stamps ?? [:], skipped), target))
                // Not after every item: waiting for the drive each time would make many small files slow.
                if Date().timeIntervalSince(lastNaming) > 2 { namePending() }
            case .cancelled:
                // copyTree removed the half-copied item; items that finished stay.
                result.stopped = true
                break copying
            case .failed(let msg):
                result.errors.append(msg)
            }
        }
        namePending()

        // 3. A move deletes the originals last, once the copies are really on the other drive.
        guard !copied.isEmpty else {
            if move { result.removedFolders = removeEmptied(emptied) }
            return result
        }
        counter.update { $0.current = savingText }   // can take a while, at 100%
        do { try flush(dest) } catch {
            result.errors.append("The originals were kept, because the copies may not have been saved: \(error.localizedDescription)")
            return result
        }
        for (item, stamps, skipped) in copied {
            var bare: [String] = []
            if !removeCopied(item, stamps, skipped: skipped, bare: &bare, control: control) {
                result.errors.append("“\(item.src.lastPathComponent)” wasn’t moved completely: some items weren’t copied, were changed during the move, no longer had their copy or couldn’t be removed, and were left in the original location.")
            }
            if let first = bare.last {   // outer ones come last
                let others = bare.count > 1 ? " and \(bare.count - 1) more" : ""
                result.errors.append("“\(first)”\(others) couldn’t be copied with all Finder tags, comments or other extra information, so the original was kept too. If you don’t need that information, you can delete the original.")
                if item.entries.count == 1 { continue }   // still where it was
            }
            // Without its copy the item wasn't moved, so its star and bookmark stay with the original.
            if FileNaming.occupied(item.target.path) { result.pairs.append((item.src, item.target)) }
        }
        result.removedFolders = removeEmptied(emptied)
        return result
    }

    /// Removes those of `folders` that hold nothing, or only Finder's view settings. Returns them with their permissions.
    static func removeEmptied(_ folders: [URL]) -> [(URL, mode_t)] {
        folders.compactMap { u in
            var st = stat()
            guard lstat(u.path, &st) == 0 else { return nil }
            if (try? FileManager.default.contentsOfDirectory(atPath: u.path)) == [".DS_Store"] { Darwin.unlink(u.path + "/.DS_Store") }
            return Darwin.rmdir(u.path) == 0 ? (u, st.st_mode & 0o7777) : nil   // fails, by design, if anything is still inside
        }
    }

    /// The sources and every folder they are in, also by the path without links.
    private static func identities(_ sources: [URL]) -> Set<FileIdentity> {
        var seen = Set<String>(), out = Set<FileIdentity>()
        for src in sources {
            for start in [src, src.deletingLastPathComponent().resolvingSymlinksInPath()] {
                var u = start
                while u.path != "/", seen.insert(u.path).inserted {
                    if let id = FileIdentity(u) { out.insert(id) }
                    u = u.deletingLastPathComponent()
                }
            }
        }
        return out
    }

    /// Whether items in `dir` can go to the Trash, found out with an empty file: asking macOS for the drive's Trash says
    /// there is none until something has been put in it.
    private static func trashWorks(in dir: URL, _ fm: FileManager) -> Bool {
        // The home folder's drive always has one, and macOS may not let the app delete the file from it again.
        if Loader.sameVolume(dir, fm.homeDirectoryForCurrentUser) { return true }
        let probe = dir.appendingPathComponent(".macxplorer-\(UUID().uuidString)")
        guard fm.createFile(atPath: probe.path, contents: nil) else { return false }
        var out: NSURL?
        let works = (try? fm.trashItem(at: probe, resultingItemURL: &out)) != nil
        try? fm.removeItem(at: out as URL? ?? probe)
        return works
    }

    /// For the question about a name clash: "12 KB, modified 3 December 2026 at 10:02".
    private static func about(_ u: URL) -> String {
        let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return (v?.fileSize.map { Fmt.bytes(Int64($0)) + ", " } ?? "") + "modified " + Fmt.longDate(v?.contentModificationDate)
    }

    /// Runs `place`, which puts a complete item at `target`, after getting the old one there out of the way: into the
    /// Trash or, on a drive without one, under another name until the new item is in place, and only then deleted. If `place`
    /// fails, the old one goes back. An item that isn't the one the user was asked about stays, and so does its name.
    private static func replacing(_ old: Old?, at target: URL, _ fm: FileManager, _ result: inout TransferResult,
                                  place: () throws -> URL) throws -> URL {
        guard let old, FileIdentity(target) == old.id else { return try place() }
        var aside: URL?
        if old.deletes {
            let u = FileNaming.unique(target.deletingLastPathComponent().appendingPathComponent(shortened(target) + ".old"),
                                      isDirectory: false, copy: false)
            try fm.moveItem(at: target, to: u)
            aside = u
        } else {
            var out: NSURL?
            try fm.trashItem(at: target, resultingItemURL: &out)
            aside = out as URL?
        }
        let placed: URL
        do { placed = try place() } catch {
            if let aside { try? fm.moveItem(at: aside, to: target) }
            throw error
        }
        guard let aside else { return placed }
        if !old.deletes {
            result.replaced.append((target, aside))
        } else {
            do { try fm.removeItem(at: aside) } catch {
                result.errors.append("“\(target.lastPathComponent)” was replaced, but the old one couldn’t be deleted completely and is now called “\(aside.lastPathComponent)”. \(error.localizedDescription)")
            }
        }
        return placed
    }

    private static let savingText = "Waiting for the drive to save the files…"

    /// Where an item is copied until it is complete. Visible, so that what a crash leaves behind can be found and deleted.
    static func partialName(_ target: URL) -> URL {
        FileNaming.unique(target.deletingLastPathComponent().appendingPathComponent(shortened(target) + ".partial"),
                          isDirectory: false, copy: false)
    }

    /// The name with room for an ending: it can be 255 long.
    private static func shortened(_ target: URL) -> String {
        var name = target.lastPathComponent
        while name.utf8.count > 230 { name.removeLast() }
        return name
    }

    /// Renames a complete copy from its partial name to `target`, or to `another()` name if something took that one
    /// meanwhile. Never replaces anything. Returns the name it got.
    private static func finalName(_ item: Item, _ target: URL, another: () -> URL) throws -> URL {
        let from = item.target.path
        var target = target, unlocked = false
        while true {
            var code = renamex_np(from, target.path, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            if [ENOTSUP, EINVAL].contains(code) {   // some drives can't refuse to replace, so look first
                code = FileNaming.occupied(target.path) ? EEXIST : Darwin.rename(from, target.path) == 0 ? 0 : errno
            }
            switch code {
            case 0:
                if unlocked { applyMetadata(from: item.src, to: target, local: isLocalVolume(target.deletingLastPathComponent())) }
                return target
            case EEXIST:
                target = another()
            case EPERM where !unlocked, EACCES where !unlocked:
                // The copy has its original's lock, or its rule against deleting (as Downloads has), and those forbid
                // renaming too. Taken off for the rename and then put back.
                unlocked = true
                lchflags(from, 0)
                if let none = acl_init(0) { acl_set_link_np(from, ACL_TYPE_EXTENDED, none); acl_free(UnsafeMutableRawPointer(none)) }
            default:
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
        }
    }

    /// Waits until everything copied to the drive `dir` is on has been written to it. Until then it can be in this Mac's
    /// memory only, and pulling the plug would lose it.
    private static func flush(_ dir: URL) throws {
        let code = sync_volume_np(dir.path, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT)   // the error itself; `errno` isn't set
        // Some network drives can't do this (WebDAV answers ENOTTY): there a move goes on without it.
        if code != 0 && ![ENOTTY, ENOTSUP, EOPNOTSUPP].contains(code) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
    }

    /// Why `items` don't fit on the disk `dest` is on, or nil if they do. Said up front, since otherwise the copy runs
    /// until the disk is full and is then removed.
    private static func shortage(_ items: [Item], _ dest: URL) -> String? {
        let needed = items.flatMap(\.entries).reduce(Int64(0)) { sum, entry in
            if case .file(let size) = entry.kind { return sum + size }
            return sum
        }
        // No free space at all is also what a share says that doesn't know.
        guard let v = try? dest.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeSupportsFileCloningKey, .volumeLocalizedNameKey]),
              let free = v.volumeAvailableCapacity, free > 0, needed > free else { return nil }
        // Copies on one APFS disk are clones, which take no space.
        if v.volumeSupportsFileCloning == true, items.contains(where: { Loader.sameVolume($0.src, dest) }) { return nil }
        // Counts what macOS can clear by itself, such as caches. Asked last, because it can take a moment.
        let clearable = (try? dest.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
        let most = max(Int64(free), clearable ?? 0)
        guard needed > most else { return nil }
        return "There isn’t enough free space on “\(v.volumeLocalizedName ?? dest.lastPathComponent)”: \(Fmt.bytes(needed)) needed, \(Fmt.bytes(most)) free."
    }

    /// Adds up the files in `urls` for the progress bar. Returns false once stopped.
    static func measure(_ urls: [URL], control: OperationControl, counter: ProgressCounter) -> Bool {
        var unreadable: [String] = []   // the work itself reports these
        return urls.allSatisfy { u in
            let type = (try? u.resourceValues(forKeys: [.fileResourceTypeKey]))?.fileResourceType
            return control.checkpoint() && enumerate(u, isDir: type == .directory, isLink: type == .symbolicLink, control: control,
                                                     counter: counter, errors: &unreadable) != nil
        }
    }

    /// Deletes `urls` for good. After Stop, `counter` says how many files are already gone.
    static func delete(_ urls: [URL], control: OperationControl, counter: ProgressCounter) -> TransferResult {
        /// macOS asks it before deleting each item, also inside folders.
        final class Watcher: NSObject, FileManagerDelegate {
            let control: OperationControl, counter: ProgressCounter
            var stopped = false
            init(_ control: OperationControl, _ counter: ProgressCounter) { self.control = control; self.counter = counter }

            private func count(_ u: URL, _ change: Int) {
                var st = stat()
                guard lstat(u.path, &st) == 0, [S_IFREG, S_IFLNK].contains(st.st_mode & S_IFMT) else { return }   // what `enumerate` counts
                counter.update { $0.files += change; $0.current = u.lastPathComponent }
            }
            func fileManager(_ fileManager: FileManager, shouldRemoveItemAt u: URL) -> Bool {
                guard control.checkpoint() else { stopped = true; return false }
                count(u, 1)
                return true
            }
            func fileManager(_ fileManager: FileManager, shouldProceedAfterError error: any Error, removingItemAt u: URL) -> Bool {
                count(u, -1)   // still there
                return false
            }
        }
        var result = TransferResult()
        guard measure(urls, control: control, counter: counter) else { return result }
        counter.update { $0.totalBytes = 0; $0.preparing = false }   // deleting takes as long for a big file as for a small one
        let fm = FileManager(), watcher = Watcher(control, counter)
        fm.delegate = watcher
        withExtendedLifetime(watcher) {
            for u in urls {
                var failure: String?
                do { try fm.removeItem(at: u) } catch { failure = "\(u.lastPathComponent): \(error.localizedDescription)" }
                if watcher.stopped { result.stopped = true; return }
                if let failure { result.errors.append(failure) } else { result.pairs.append((u, u)) }
            }
        }
        return result
    }

    private static func enumerate(_ src: URL, isDir: Bool, isLink: Bool,
                                  control: OperationControl, counter: ProgressCounter,
                                  errors: inout [String]) -> [Entry]? {
        let fm = FileManager.default
        if isLink {
            let dest = (try? fm.destinationOfSymbolicLink(atPath: src.path)) ?? ""
            counter.update { $0.totalFiles += 1 }
            return [Entry(rel: "", kind: .link(dest))]
        }
        if !isDir {
            let size = Int64((try? src.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            counter.update { $0.totalFiles += 1; $0.totalBytes += size }
            return [Entry(rel: "", kind: .file(size))]
        }
        var out = [Entry(rel: "", kind: .dir)]
        let keys: [URLResourceKey] = [.fileResourceTypeKey, .fileSizeKey]
        // A folder that can't be read is reported, not skipped: otherwise the copy looks complete but isn't.
        var unreadable: [String] = []
        guard let e = fm.enumerator(at: src, includingPropertiesForKeys: keys, options: [.producesRelativePathURLs],
                                    errorHandler: { u, err in
                                        unreadable.append("Couldn’t read “\(u.lastPathComponent)”, so it wasn’t copied: \(err.localizedDescription)")
                                        return true
                                    })
        else { return out }
        while let u = e.nextObject() as? URL {
            guard control.checkpoint() else { return nil }
            let rel = u.relativePath
            let v = try? u.resourceValues(forKeys: Set(keys))
            switch v?.fileResourceType {
            case .directory?:
                out.append(Entry(rel: rel, kind: .dir))
            case .symbolicLink?:
                let dest = (try? fm.destinationOfSymbolicLink(atPath: src.appendingPathComponent(rel).path)) ?? ""
                out.append(Entry(rel: rel, kind: .link(dest)))
                counter.update { $0.totalFiles += 1 }
            case .regular?:
                let size = Int64(v?.fileSize ?? 0)
                out.append(Entry(rel: rel, kind: .file(size)))
                counter.update { $0.totalFiles += 1; $0.totalBytes += size }
            default:
                continue   // sockets, devices, etc.
            }
        }
        errors += unreadable
        return out
    }

    /// `stamps`, if given, gets each file's stamp from just before it was copied, by relative path. Anything inside the
    /// item that can't be copied goes in `skipped` with its error, and the rest is still copied; what is in a skipped
    /// folder is skipped too, with an empty error, since the folder's own says it. `unsaved` is set once data was written
    /// that the drive may not have saved yet.
    private static func copyTree(_ item: Item, stamps: inout [String: Stamp]?, skipped: inout [String: String], unsaved: inout Bool,
                                 control: OperationControl, counter: ProgressCounter) -> Outcome {
        let fm = FileManager.default
        let local = isLocalVolume(item.target.deletingLastPathComponent())
        // Something else may have taken the partial name since it was picked.
        // Until our top-level item exists, whatever is there isn't ours to remove.
        var created = false
        func removingPartial(_ outcome: Outcome) -> Outcome {
            if created, (try? fm.removeItem(at: item.target)) == nil {
                // Locked files are copied with their lock and can't be deleted. This is our own copy, so unlock it.
                for entry in item.entries { lchflags(item.target.path + (entry.rel.isEmpty ? "" : "/" + entry.rel), 0) }
                try? fm.removeItem(at: item.target)
            }
            return outcome
        }
        for entry in item.entries {
            guard control.checkpoint() else { return removingPartial(.cancelled) }
            let s = entry.rel.isEmpty ? item.src : item.src.appendingPathComponent(entry.rel)
            let d = entry.rel.isEmpty ? item.target : item.target.appendingPathComponent(entry.rel)
            if skipped[(entry.rel as NSString).deletingLastPathComponent] != nil { skipped[entry.rel] = ""; continue }
            do {
                switch entry.kind {
                case .dir:
                    // Owner-only until the source's permissions are applied at the end. Never merges into an
                    // existing folder: parents come before their contents, so each one is new.
                    try fm.createDirectory(at: d, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                case .link(let dest):
                    try fm.createSymbolicLink(atPath: d.path, withDestinationPath: dest)
                    if listxattr(s.path, nil, 0, XATTR_NOFOLLOW) > 0 {
                        _ = copyfile(s.path, d.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_NOFOLLOW))
                    }
                    counter.update { $0.files += 1 }
                case .file(let size):
                    counter.update { $0.current = s.lastPathComponent }
                    stamps?[entry.rel] = Stamp(s.path)
                    guard try copyFile(s, d, size: size, local: local, unsaved: &unsaved, control: control, counter: counter) else {
                        return removingPartial(.cancelled)
                    }
                    counter.update { $0.files += 1 }
                }
                created = true
            } catch {
                // The item itself failed, the disk is full or a drive is gone: going on can't work.
                let e = error as NSError
                let full = e.domain == NSPOSIXErrorDomain && [ENOSPC, EDQUOT].contains(Int32(e.code))
                if entry.rel.isEmpty || full || !FileNaming.occupied(item.src.path) || !FileNaming.occupied(item.target.path) {
                    return removingPartial(.failed("\(s.lastPathComponent): \(error.localizedDescription)"))
                }
                skipped[entry.rel] = "“\(s.lastPathComponent)” wasn’t copied: \(error.localizedDescription)"
            }
        }
        // Folder permissions and dates last, so writing their contents doesn't bump them.
        for entry in item.entries.reversed() where skipped[entry.rel] == nil {
            if case .dir = entry.kind {
                let s = entry.rel.isEmpty ? item.src : item.src.appendingPathComponent(entry.rel)
                let d = entry.rel.isEmpty ? item.target : item.target.appendingPathComponent(entry.rel)
                applyMetadata(from: s, to: d, local: local)
            }
        }
        return .done
    }

    /// After copying between volumes for a move, removes only what was copied, deepest first. Anything the copy
    /// didn't include (`skipped`, sockets, pipes, files added or saved again during the move) stays, along with the
    /// folders holding it. So does anything whose copy is gone: until now both could be seen, so the user may have taken
    /// the copy for a spare one and deleted it, or the drive may be lost. An item whose copy lacks its tags stays too, with its
    /// name in `bare`. Returns false if anything else was left behind.
    private static func removeCopied(_ item: Item, _ stamps: [String: Stamp], skipped: [String: String],
                                     bare: inout [String], control: OperationControl) -> Bool {
        var clean = skipped.isEmpty
        for entry in item.entries.reversed() where skipped[entry.rel] == nil {
            let s = entry.rel.isEmpty ? item.src : item.src.appendingPathComponent(entry.rel)
            let d = entry.rel.isEmpty ? item.target : item.target.appendingPathComponent(entry.rel)
            _ = control.checkpoint()   // Pause holds this too; after Stop, what was copied is still moved
            guard FileNaming.occupied(d.path) else { clean = false; continue }
            guard hasAttributes(of: s, d) else { bare.append(s.lastPathComponent); continue }
            switch entry.kind {
            case .dir:
                // Fails, by design, if anything is still inside.
                if Darwin.rmdir(s.path) != 0 && (errno != ENOTEMPTY || bare.isEmpty) { clean = false }
            case .file:
                guard let now = Stamp(s.path) else { if errno != ENOENT { clean = false }; continue }
                if now != stamps[entry.rel] || (Darwin.unlink(s.path) != 0 && errno != ENOENT) { clean = false }
            case .link(let dest):
                guard FileNaming.occupied(s.path) else { continue }
                let same = (try? FileManager.default.destinationOfSymbolicLink(atPath: s.path)) == dest
                if !same || (Darwin.unlink(s.path) != 0 && errno != ENOENT) { clean = false }
            }
        }
        return clean
    }

    /// Whether the copy `d` has the extended attributes of `s` that someone could miss: Finder's tags, comments and labels,
    /// resource forks, and what other apps added. The rest is macOS's own bookkeeping, some of which can't be copied.
    /// Looks at the copy itself, since `copyfile` doesn't report every failure.
    private static func hasAttributes(of s: URL, _ d: URL) -> Bool {
        let length = listxattr(s.path, nil, 0, XATTR_NOFOLLOW)
        guard length > 0 else { return length == 0 || [ENOTSUP, EPERM, ENOENT].contains(errno) }
        var list = [UInt8](repeating: 0, count: length)
        guard listxattr(s.path, &list, length, XATTR_NOFOLLOW) == length else { return false }
        let finder = ["com.apple.metadata:_kMDItemUserTags", "com.apple.metadata:kMDItemFinderComment", "com.apple.FinderInfo", "com.apple.ResourceFork"]
        return list.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            .filter { !$0.hasPrefix("com.apple.") || finder.contains($0) }
            .allSatisfy { name in
                let size = getxattr(s.path, name, nil, 0, 0, XATTR_NOFOLLOW)
                return size >= 0 && getxattr(d.path, name, nil, 0, 0, XATTR_NOFOLLOW) == size
            }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    /// Copies file data in chunks, checking for pause/stop between chunks. Returns false if cancelled.
    private static func copyFile(_ s: URL, _ d: URL, size: Int64, local: Bool, unsaved: inout Bool,
                                 control: OperationControl, counter: ProgressCounter) throws -> Bool {
        // On the same APFS disk, a clone is instant, takes no extra space and keeps metadata, like Finder's copies.
        // Between disks it fails (EXDEV) and the data is copied below.
        if local && clonefile(s.path, d.path, UInt32(CLONE_NOFOLLOW)) == 0 {
            counter.update { $0.bytes += size }
            return true
        }
        let inFD = Darwin.open(s.path, O_RDONLY)
        guard inFD >= 0 else { throw posixError() }
        defer { Darwin.close(inFD) }
        // Owner-only while copying, so other users can't read a private file mid-copy.
        let outFD = Darwin.open(d.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard outFD >= 0 else { throw posixError() }
        unsaved = true
        var finished = false
        var closed = false
        defer {
            if !closed { Darwin.close(outFD) }
            if !finished { Darwin.unlink(d.path) }
        }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while true {
            guard control.checkpoint() else { return false }
            let n = Darwin.read(inFD, buf, chunk)
            if n < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            if n == 0 { break }
            var off = 0
            while off < n {
                let w = Darwin.write(outFD, buf + off, n - off)
                if w < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                off += w
            }
            counter.update { $0.bytes += Int64(n) }
            if throttle > 0 { usleep(useconds_t(Double(n) / throttle * 1_000_000)) }
        }
        if local {
            try closeChecked(outFD, &closed)
            finished = true
            applyMetadata(from: s, to: d, local: true)
        } else {
            // The share stamps the modified date and file flags when it receives the last of the data,
            // which can be at close, so those go on after closing; the rest goes through the open files.
            var st = stat()
            let haveStat = fstat(inFD, &st) == 0
            if haveStat { applyNetworkMetadata(inFD: inFD, outFD: outFD, st: st) }
            try closeChecked(outFD, &closed)
            finished = true
            if haveStat {
                _ = setAttributes(d.path, st, mode: nil)
                let flags = st.st_flags & UInt32(UF_SETTABLE)
                if flags != 0 { _ = chflags(d.path, flags) }
            }
        }
        return true
    }

    /// Network file systems can report a failed write (disk full, lost connection) only at close.
    /// The descriptor is gone either way, so it is marked closed before checking.
    private static func closeChecked(_ fd: Int32, _ closed: inout Bool) throws {
        closed = true
        if Darwin.close(fd) != 0 { throw posixError() }
    }

    /// Whether a folder is on this Mac's own disks rather than a network share.
    private static func isLocalVolume(_ dir: URL) -> Bool {
        var fs = statfs()
        guard statfs(dir.path, &fs) == 0 else { return false }
        return fs.f_flags & UInt32(MNT_LOCAL) != 0
    }

    /// Copies permissions, dates, extended attributes and ACLs. Some network shares refuse part of that;
    /// then at least the permission bits are applied, and if even that fails the copy stays owner-only.
    private static func applyMetadata(from s: URL, to d: URL, local: Bool) {
        if !local {
            applyNetworkMetadata(from: s, to: d)
            return
        }
        if copyfile(s.path, d.path, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_ACL)) == 0 { return }
        var st = stat()
        if stat(s.path, &st) == 0 { _ = chmod(d.path, st.st_mode & 0o7777) }
    }

    /// The same for a network share, in as few round trips as possible: every call there waits on the
    /// server, and `copyfile` makes about a dozen per file. Extended attributes are copied only when the
    /// source has some; dates and permissions go in one call; owner and ACLs are left to the share.
    private static func applyNetworkMetadata(from s: URL, to d: URL) {
        var st = stat()
        guard lstat(s.path, &st) == 0 else { return }
        if listxattr(s.path, nil, 0, XATTR_NOFOLLOW) > 0 {
            _ = copyfile(s.path, d.path, nil, copyfile_flags_t(COPYFILE_XATTR))
        }
        let mode = UInt32(st.st_mode & 0o7777)
        if !setAttributes(d.path, st, mode: mode) {
            _ = setAttributes(d.path, st, mode: nil)
            _ = chmod(d.path, mode_t(mode))
        }
        // Flags such as “hidden” only when there are some; settable by the owner only.
        let flags = st.st_flags & UInt32(UF_SETTABLE)
        if flags != 0 { _ = chflags(d.path, flags) }
    }

    /// For a file just written: tags and permissions through the open files, which saves the server a
    /// path lookup each. Dates and flags are set after closing.
    private static func applyNetworkMetadata(inFD: Int32, outFD: Int32, st: stat) {
        if flistxattr(inFD, nil, 0, 0) > 0 {
            _ = fcopyfile(inFD, outFD, nil, copyfile_flags_t(COPYFILE_XATTR))
        }
        _ = fchmod(outFD, mode_t(st.st_mode & 0o7777))
    }

    /// Creation, modification and access dates, plus the permission bits if given, in one setattrlist call.
    private static func setAttributes(_ path: String, _ st: stat, mode: UInt32?) -> Bool {
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME | ATTR_CMN_ACCTIME)
        if mode != nil { list.commonattr |= attrgroup_t(ATTR_CMN_ACCESSMASK) }
        let ts = MemoryLayout<timespec>.size
        let size = ts * 3 + (mode != nil ? 4 : 0)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buf.deallocate() }
        // Values go in the order of their attribute bits: creation, modification, access, mode.
        buf.storeBytes(of: st.st_birthtimespec, toByteOffset: 0, as: timespec.self)
        buf.storeBytes(of: st.st_mtimespec, toByteOffset: ts, as: timespec.self)
        buf.storeBytes(of: st.st_atimespec, toByteOffset: ts * 2, as: timespec.self)
        if let mode { buf.storeBytes(of: mode, toByteOffset: ts * 3, as: UInt32.self) }
        return setattrlist(path, &list, buf, size, UInt32(FSOPT_NOFOLLOW)) == 0
    }
}

// MARK: - One job, as the UI sees it

@MainActor @Observable
final class FileOperation: Identifiable {
    enum Phase { case preparing, running, paused, finished, cancelled, failed }

    enum Job { case copy, move, compress, extract, delete }
    typealias Work = @Sendable (OperationControl, ProgressCounter) -> TransferResult

    let id = UUID()
    let job: Job
    let sources: [URL]
    let destination: URL
    let restores: Bool   // from the Trash
    private let work: Work
    var move: Bool { job == .move }

    private(set) var phase: Phase = .preparing
    private(set) var totalBytes: Int64 = 0
    private(set) var doneBytes: Int64 = 0
    private(set) var totalFiles = 0
    private(set) var doneFiles = 0
    private(set) var currentName = ""
    private(set) var bytesPerSecond: Double = 0
    private(set) var errors: [String] = []
    private(set) var startDate = Date()
    private(set) var endDate: Date?
    @ObservationIgnored private(set) var result = TransferResult()
    var completed: [(URL, URL)] { result.pairs }

    @ObservationIgnored let control = OperationControl()
    @ObservationIgnored let counter = ProgressCounter()
    @ObservationIgnored var onFinish: (@MainActor (FileOperation) -> Void)?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastBytes: Int64 = 0
    @ObservationIgnored private var lastTick = Date()
    @ObservationIgnored private(set) var activity: NSObjectProtocol?

    init(sources: [URL], destination: URL, move: Bool, names: [URL: String] = [:], restores: Bool = false, resolve: ClashResolver? = nil) {
        self.restores = restores
        self.sources = sources
        self.destination = destination
        job = move ? .move : .copy
        work = { TransferEngine.run(sources: sources, dest: destination, move: move, names: names, resolve: resolve, control: $0, counter: $1) }
    }

    /// `work` runs on its own thread.
    init(_ job: Job, _ sources: [URL], in folder: URL, work: @escaping Work) {
        self.job = job
        self.sources = sources
        self.work = work
        destination = folder
        restores = false
    }

    var isActive: Bool { phase == .preparing || phase == .running || phase == .paused }
    var isPaused: Bool { phase == .paused }

    var fraction: Double {
        if phase == .finished { return 1 }
        guard totalBytes > 0 else { return totalFiles > 0 ? Double(doneFiles) / Double(totalFiles) : 0 }
        return min(1, Double(doneBytes) / Double(totalBytes))
    }

    private var verb: (active: String, done: String) {
        switch job {
        case .copy: return ("Copying", "Copied")
        case .move: return ("Moving", "Moved")
        case .compress: return ("Compressing", "Compressed")
        case .extract: return ("Extracting", "Extracted")
        case .delete: return ("Deleting", "Deleted")
        }
    }

    var icon: String {
        switch job {
        case .copy: return "doc.on.doc.fill"
        case .move: return "arrow.right.doc.on.clipboard"
        case .compress, .extract: return "archivebox.fill"
        case .delete: return "trash.fill"
        }
    }

    var stopHelp: String {
        switch job {
        case .copy, .move: return "Stop — finished items are kept, the one in progress is removed"
        case .compress: return "Stop — the unfinished archive is removed"
        case .extract: return "Stop — what was extracted so far is removed"
        case .delete: return "Stop — files already deleted can’t be brought back"
        }
    }

    private var what: String {
        sources.count == 1 ? "“\(sources[0].lastPathComponent)”" : "\(sources.count) items"
    }

    private var whereTo: String { restores ? "where \(sources.count == 1 ? "it was" : "they were")" : "“\(Location.displayName(destination))”" }

    var title: String {
        if ![.copy, .move].contains(job) {
            switch phase {
            case .preparing, .running, .paused: return "\(verb.active) \(what)"
            case .finished: return "\(verb.done) \(what)"
            case .cancelled: return "\(verb.active) \(what) stopped"
            case .failed: return "\(verb.active) \(what) failed"
            }
        }
        switch phase {
        case .preparing, .running, .paused: return "\(verb.active) \(what) to \(whereTo)"
        case .finished where completed.isEmpty && result.skipped > 0: return "Nothing was \(verb.done.lowercased()) to \(whereTo)"
        case .finished: return "\(verb.done) \(what) to \(whereTo)"
        case .cancelled: return "\(move ? "Move" : "Copy") to \(whereTo) stopped"
        case .failed: return "\(move ? "Move" : "Copy") to \(whereTo) failed"
        }
    }

    var detail: String {
        let total = Fmt.bytes(totalBytes)
        let progress = job == .delete ? "\(doneFiles) of \(totalFiles) file\(totalFiles == 1 ? "" : "s")" : "\(Fmt.bytes(doneBytes)) of \(total)"
        switch phase {
        case .preparing:
            return "Preparing… \(totalFiles) file\(totalFiles == 1 ? "" : "s"), \(total)"
        case .running:
            if job == .delete { return progress }
            var parts = job == .extract ? [] : [progress]
            if bytesPerSecond > 1 {
                if job != .extract { parts.append("\(Fmt.bytes(Int64(bytesPerSecond)))/s") }
                let remaining = Double(max(totalBytes - doneBytes, 0)) / bytesPerSecond
                parts.append(Self.eta(remaining))
            } else {
                parts.append("estimating time…")
            }
            return parts.joined(separator: " — ")
        case .paused:
            if job == .extract { return "Paused" }
            if job == .compress || job == .delete { return "Paused — \(progress)" }
            return "Paused — \(progress), file \(min(doneFiles + 1, totalFiles)) of \(totalFiles)"
        case .finished:
            let secs = (endDate ?? Date()).timeIntervalSince(startDate)
            let skipped = result.skipped == 0 ? "" : " — \(result.skipped) skipped"
            let tail = errors.isEmpty ? "" : " — \(errors.count) problem\(errors.count == 1 ? "" : "s")"
            let files = "\(doneFiles) file\(doneFiles == 1 ? "" : "s")", bytes = Fmt.bytes(max(doneBytes, totalBytes))
            let amount: String
            switch job {
            case .copy, .move: amount = "\(files), \(bytes)"
            case .compress: amount = bytes
            case .extract: amount = "Done"
            case .delete: amount = files
            }
            return "\(amount) in \(Self.duration(secs))\(skipped)\(tail)"
        case .cancelled:
            // The counter stays as the worker left it, so this says whether copying had begun.
            if counter.snapshot.preparing { return "Stopped before anything was \(verb.done.lowercased())" }
            switch job {
            case .copy, .move: break
            case .compress: return errors.isEmpty ? "The unfinished archive was removed" : "Stopped"
            case .extract: return errors.isEmpty ? "What was extracted so far was removed" : "Stopped"
            case .delete:
                return doneFiles == 0 ? "Stopped before any file was deleted"
                    : "\(progress) \(doneFiles == 1 ? "was" : "were") already deleted and can’t be brought back. The rest was kept."
            }
            if result.merged { return "Stopped after \(completed.count) item\(completed.count == 1 ? "" : "s") — the unfinished item was removed" }
            return "Stopped after \(completed.count) of \(sources.count) item\(sources.count == 1 ? "" : "s") — the unfinished item was removed"
        case .failed:
            return errors.first ?? "Unknown error"
        }
    }

    private static func duration(_ secs: Double) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = secs >= 3600 ? [.hour, .minute] : (secs >= 60 ? [.minute, .second] : [.second])
        f.unitsStyle = .abbreviated
        return f.string(from: max(secs, 1)) ?? ""
    }

    private static func eta(_ secs: Double) -> String {
        if secs < 5 { return "a few seconds left" }
        let f = DateComponentsFormatter()
        f.allowedUnits = [.hour, .minute, .second]
        f.unitsStyle = .full
        f.maximumUnitCount = 1
        return "about \(f.string(from: secs) ?? "") left"
    }

    // MARK: Control

    func start() {
        Operations.shared.add(self)
        startDate = Date()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let work = self.work, control = self.control, counter = self.counter
        keepAwake(true)
        // A thread of its own: a copy, even a paused one, would hold one of the few that Swift tasks share, and with
        // enough copies no folder could load anymore.
        let worker = Thread { [weak self] in
            let result = work(control, counter)
            Task { @MainActor in self?.finish(result) }
        }
        worker.qualityOfService = .userInitiated
        worker.start()
    }

    /// While on, the Mac doesn't go to sleep by itself and macOS doesn't slow MacXplorer down in the background.
    private func keepAwake(_ on: Bool) {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = on ? ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Working on files") : nil
    }

    func pause() {
        guard phase == .running || phase == .preparing else { return }
        control.pause()
        keepAwake(false)
        phase = .paused
        bytesPerSecond = 0
    }

    func resume() {
        guard phase == .paused else { return }
        control.resume()
        keepAwake(true)
        phase = counter.snapshot.preparing ? .preparing : .running
        lastTick = Date()
        lastBytes = doneBytes
    }

    func togglePause() { isPaused ? resume() : pause() }

    func cancel() { control.cancel() }

    private func tick() {
        let s = counter.snapshot
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        if phase != .paused {
            phase = s.preparing ? .preparing : .running
            if !s.preparing && dt > 0 {
                let inst = Double(s.bytes - lastBytes) / dt
                bytesPerSecond = bytesPerSecond == 0 ? inst : bytesPerSecond * 0.75 + inst * 0.25
            }
        }
        lastTick = now
        lastBytes = s.bytes
        doneBytes = s.bytes
        doneFiles = s.files
        totalBytes = s.totalBytes
        totalFiles = s.totalFiles
        currentName = s.current
    }

    private func finish(_ result: TransferResult) {
        tick()
        timer?.invalidate()
        timer = nil
        keepAwake(false)
        endDate = Date()
        self.result = result
        errors = result.errors
        if control.isCancelled && (result.stopped || counter.snapshot.preparing) { phase = .cancelled }   // else Stop came too late
        else if result.pairs.isEmpty && !result.errors.isEmpty { phase = .failed }
        else { phase = .finished }
        onFinish?(self)
        Operations.shared.finished(self)
    }
}

// MARK: - Asking about a name clash

extension Clash {
    /// Asks in an alert, from the worker's thread. Not on the main queue, which would stand still while the alert is open.
    static let ask: ClashResolver = { clash in
        final class Reply: @unchecked Sendable { var value: (answer: ClashAnswer, forAll: Bool) = (.stop, false) }
        let reply = Reply(), done = DispatchSemaphore(value: 0)
        RunLoop.main.perform {
            reply.value = MainActor.assumeIsolated { clash.runAlert() }
            done.signal()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        done.wait()
        return reply.value
    }

    /// In button order; the first is what Return does, so never Replace.
    var choices: [(title: String, answer: ClashAnswer)] {
        (canMerge ? [("Merge", .merge)] : []) + [("Keep Both", .keepBoth)] + (canReplace ? [("Replace", .replace)] : [])
            + [("Skip", .skip), ("Stop", .stop)]
    }

    var explanation: String {
        var lines = ["Already there: \(aboutExisting)", "New: \(aboutSource)", ""]
        if canMerge { lines.append("Merge puts what is in the new folder into the existing one, and asks about files that are in both.") }
        if canReplace {
            let what = existingIsFolder ? "the existing folder and everything in it" : "the existing one"
            lines.append(deletes ? "This drive has no Trash: Replace deletes \(what) for good, and Undo can’t bring it back."
                                 : "Replace moves \(what) to the Trash.")
        }
        return lines.joined(separator: "\n")
    }

    @MainActor private func runAlert() -> (answer: ClashAnswer, forAll: Bool) {
        let a = NSAlert(), choices = self.choices
        a.messageText = "“\(existing.lastPathComponent)” already exists in “\(Location.displayName(existing.deletingLastPathComponent()))”"
        a.informativeText = explanation
        for c in choices {
            let b = a.addButton(withTitle: c.title)
            if c.answer == .replace { b.hasDestructiveAction = true }
            if c.answer == .stop { b.keyEquivalent = "\u{1b}" }
        }
        a.showsSuppressionButton = more
        a.suppressionButton?.title = canMerge ? "Do this for all folders" : "Do this for all"
        let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return (choices.indices.contains(i) ? choices[i].answer : .stop, a.suppressionButton?.state == .on)
    }
}

// MARK: - All operations (drives the toolbar progress ring and popover)

@MainActor @Observable
final class Operations {
    static let shared = Operations()

    /// Other background work without its own progress (moving to the Trash, emptying it through Finder).
    var running = 0
    private(set) var transfers: [FileOperation] = []

    var active: [FileOperation] { transfers.filter(\.isActive) }
    var hasActiveTransfers: Bool { transfers.contains(where: \.isActive) }
    var anyPaused: Bool { !active.isEmpty && active.allSatisfy(\.isPaused) }
    var hasFinished: Bool { transfers.contains { !$0.isActive } }

    var overallFraction: Double {
        let list = active
        guard !list.isEmpty else { return 1 }
        let total = list.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard total > 0 else { return list.reduce(0) { $0 + $1.fraction } / Double(list.count) }
        return min(1, Double(list.reduce(Int64(0)) { $0 + $1.doneBytes }) / Double(total))
    }

    func add(_ op: FileOperation) {
        transfers.append(op)
        updateDockBadge()
    }

    func finished(_ op: FileOperation) {
        updateDockBadge()
        // Successful jobs tidy themselves away; stopped or failed ones stay until cleared.
        guard op.phase == .finished && op.errors.isEmpty else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.transfers.removeAll { $0.id == op.id }
        }
    }

    func clearFinished() { transfers.removeAll { !$0.isActive } }
    func cancelAll() { active.forEach { $0.cancel() } }
    func pauseAll() { active.forEach { $0.pause() } }
    func resumeAll() { active.forEach { $0.resume() } }

    func updateDockBadge() {
        let n = active.count
        NSApplication.shared.dockTile.badgeLabel = n > 0 ? "\(n)" : nil
    }
}
