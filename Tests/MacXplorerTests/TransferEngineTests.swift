import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MacXplorer

/// The copy engine writes and deletes user files, so its main paths are checked on a real temp folder.
/// One at a time: many tests block the few threads Swift tasks share, so together they starve each other and time out.
@Suite(.serialized) struct TransferEngineTests {
    let fm = FileManager.default
    let root: URL, src: URL, dest: URL

    /// src/sub/a.txt, a symlink src/link -> sub/a.txt, and an empty dest folder.
    init() throws {
        root = fm.temporaryDirectory.appendingPathComponent("macxplorer-test-\(UUID().uuidString)")
        src = root.appendingPathComponent("src")
        dest = root.appendingPathComponent("dest")
        try fm.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: src.appendingPathComponent("sub/a.txt"))
        try fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "sub/a.txt")
    }

    private func run(_ sources: [URL], to d: URL, move: Bool = false, control: OperationControl = OperationControl()) -> TransferResult {
        TransferEngine.run(sources: sources, dest: d, move: move, control: control, counter: ProgressCounter())
    }

    @Test func copiesTreeAndPicksFreeName() throws {
        defer { try? fm.removeItem(at: root) }
        let r = run([src], to: dest)
        #expect(r.errors.isEmpty)
        let out = dest.appendingPathComponent("src")
        #expect(try String(contentsOf: out.appendingPathComponent("sub/a.txt"), encoding: .utf8) == "hello")
        #expect(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("link").path) == "sub/a.txt")
        #expect(fm.fileExists(atPath: src.appendingPathComponent("sub/a.txt").path))   // a copy keeps the source

        let again = run([src], to: dest)
        #expect(again.pairs.first?.1.lastPathComponent == "src (copy)")
    }

    @Test func refusesCopyIntoItself() {
        defer { try? fm.removeItem(at: root) }
        let sub = src.appendingPathComponent("sub")
        let r = run([src], to: sub)
        #expect(r.errors.count == 1)
        #expect(!fm.fileExists(atPath: sub.appendingPathComponent("src").path))
    }

    @Test func stoppedCopyWritesNothing() throws {
        defer { try? fm.removeItem(at: root) }
        let control = OperationControl()
        control.cancel()
        let r = run([src], to: dest, control: control)
        #expect(r.pairs.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: dest.path).isEmpty)
    }

    @Test func moveKeepsData() throws {
        defer { try? fm.removeItem(at: root) }
        let r = run([src], to: dest, move: true)
        #expect(r.errors.isEmpty)
        #expect(!fm.fileExists(atPath: src.path))
        #expect(try String(contentsOf: dest.appendingPathComponent("src/sub/a.txt"), encoding: .utf8) == "hello")
    }

    /// Stop pressed once everything is moved: the panel says it's done, not that an unfinished item was removed. Also
    /// when another item failed.
    @MainActor @Test func stopAfterTheLastItemSaysFinished() async throws {
        defer { try? fm.removeItem(at: root) }
        _ = NSApplication.shared
        let op = FileOperation(sources: [root.appendingPathComponent("gone"), src], destination: dest, move: true)
        op.start()
        for _ in 0..<50_000 where op.counter.snapshot.files < 1 { usleep(100) }   // keeps the main thread, so the end isn't handled yet
        op.cancel()
        try await waitFor("the end") { !op.isActive }
        #expect(op.phase == .finished && op.completed.count == 1 && op.errors.count == 1)
    }

    /// A small disk image stands in for another drive. Detach it with `detach`.
    private func attachDrive(format: String = "APFS", size: String = "20m") throws -> URL {
        let image = root.appendingPathComponent("drive.dmg")
        let mount = root.appendingPathComponent("drive")
        let made = Shell.run("/usr/bin/hdiutil", ["create", "-size", size, "-fs", format, "-volname", "MXTEST", image.path])
        try #require(made.status == 0, "hdiutil create: \(made.output)")
        let attached = Shell.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse"])
        try #require(attached.status == 0, "hdiutil attach: \(attached.output)")
        #expect(!Loader.sameVolume(src, mount))
        return mount
    }

    /// Keeps the main thread answering meanwhile: macOS asks this process too before it unmounts, and waits 10 s for it.
    /// On its own thread: when every test waits here at once, the shared queue has no thread left to run it.
    private func detach(_ mount: URL) {
        let done = DispatchGroup()
        done.enter()
        Thread.detachNewThread {
            _ = Shell.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"])
            done.leave()
        }
        while done.wait(timeout: .now() + 0.01) == .timedOut { RunLoop.current.run(until: Date()) }
    }

    /// A move to another drive copies the data in chunks, then deletes the original: the path that can lose data.
    @Test func moveBetweenDrivesCopiesThenRemovesSource() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }

        // Larger than one 1 MB chunk, so the copy loop runs more than once.
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })
        try big.write(to: src.appendingPathComponent("big.bin"))

        let r = run([src], to: mount, move: true)
        #expect(r.errors.isEmpty)
        let out = mount.appendingPathComponent("src")
        #expect(try Data(contentsOf: out.appendingPathComponent("big.bin")) == big)
        #expect(try String(contentsOf: out.appendingPathComponent("sub/a.txt"), encoding: .utf8) == "hello")
        #expect(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("link").path) == "sub/a.txt")
        #expect(!fm.fileExists(atPath: src.path))
    }

    /// A move deletes the originals only once the copies are really on the other drive, not still in the Mac's memory.
    /// Copying the drive's image file at that moment shows what a pulled plug would leave.
    @Test func moveBetweenDrivesWaitsForTheDrive() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(format: "HFS+")
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) }), image = root.path + "/drive.dmg"
        try big.write(to: src.appendingPathComponent("big.bin"))
        let r = run([src], to: mount, move: true)
        #expect(clonefile(image, root.path + "/pulled.dmg", 0) == 0)
        detach(mount)
        #expect(r.errors.isEmpty && !fm.fileExists(atPath: src.path))
        let attached = Shell.run("/usr/bin/hdiutil", ["attach", root.path + "/pulled.dmg", "-mountpoint", mount.path, "-nobrowse"])
        try #require(attached.status == 0, "\(attached.output)")
        defer { detach(mount) }
        #expect((try? Data(contentsOf: mount.appendingPathComponent("src/big.bin"))) == big)
    }

    /// A copy that couldn't get its original's tags must not cost the original. On a FAT drive tags go in a file "._name";
    /// a folder with that name stands in for a drive that can't store them.
    @Test func moveKeepsOriginalsWhoseTagsWereNotCopied() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(format: "MS-DOS")
        defer { detach(mount) }
        let tag = "com.apple.metadata:_kMDItemUserTags"
        let good = root.appendingPathComponent("good.txt"), bad = root.appendingPathComponent("bad.txt"), system = root.appendingPathComponent("system.txt")
        let inner = src.appendingPathComponent("sub/a.txt"), link = src.appendingPathComponent("link")
        for u in [good, bad, system] { try Data("x".utf8).write(to: u) }
        for u in [good, bad, inner, link] { #expect(setxattr(u.path, tag, "red", 3, 0, XATTR_NOFOLLOW) == 0) }
        #expect(setxattr(system.path, "com.apple.lastuseddate#PS", "x", 1, 0, 0) == 0)   // nobody misses this one
        for name in ["bad.txt", "system.txt"] {
            try fm.createDirectory(at: mount.appendingPathComponent("._\(name).partial"), withIntermediateDirectories: true)
        }

        let r = run([good, bad, system, src], to: mount, move: true)
        #expect(r.errors.count == 1 && r.errors.first?.contains("“bad.txt”") == true, "\(r.errors)")
        #expect(r.pairs.map(\.0) == [good, system, src])
        #expect(getxattr(bad.path, tag, nil, 0, 0, 0) == 3 && fm.fileExists(atPath: mount.path + "/bad.txt"))
        for u in [good, system, src] { #expect(!fm.fileExists(atPath: u.path)) }
        for path in ["good.txt", "src/sub/a.txt", "src/link"] {
            #expect(getxattr(mount.path + "/" + path, tag, nil, 0, 0, XATTR_NOFOLLOW) == 3, "\(path)")
        }
    }

    /// Half-way through a copy, which is what a crash or a lost drive would leave, nothing has the real name yet. Stop
    /// removes it.
    @Test(arguments: ["big.bin", ""]) func unfinishedCopyNeverHasTheRealName(_ part: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(size: "600m")
        defer { detach(mount) }
        let big = src.appendingPathComponent("big.bin")
        try Data().write(to: big)
        #expect(truncate(big.path, 500_000_000) == 0)   // big enough to be caught half-way, yet takes no space itself
        let item = part.isEmpty ? src : src.appendingPathComponent(part)
        let control = OperationControl(), counter = ProgressCounter()
        let copy = Task.detached {
            TransferEngine.run(sources: [item], dest: mount, move: false, control: control, counter: counter)
        }
        for _ in 0..<500_000 where counter.snapshot.bytes == 0 { usleep(10) }
        control.pause()
        usleep(100_000)   // lets the chunk being written finish
        try #require(counter.snapshot.bytes < 500_000_000)
        let there = try fm.contentsOfDirectory(atPath: mount.path).filter { !$0.hasPrefix(".") }
        #expect(there == [item.lastPathComponent + ".partial"])
        control.cancel()
        #expect(await copy.value.pairs.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: mount.path).filter { !$0.hasPrefix(".") }.isEmpty)
    }

    /// What stops a file or folder from being renamed (a lock, a rule against deleting it, no write permission) must
    /// neither stop its copy from getting its name nor be lost, on this drive and on others. A very long name works too.
    @Test(arguments: ["APFS", "HFS+", "ExFAT"]) func protectedItemsGetTheirNames(_ format: String) throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(format: format)
        defer { detach(mount) }
        let locked = root.appendingPathComponent("locked.txt"), rule = root.appendingPathComponent("rule")
        let readOnly = root.appendingPathComponent("readonly"), long = root.appendingPathComponent(String(repeating: "x", count: 251) + ".txt")
        try Data("x".utf8).write(to: locked)
        try Data("x".utf8).write(to: long)
        for d in [rule, readOnly] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try #require(Shell.run("/bin/chmod", ["+a", "everyone deny delete", rule.path]).status == 0)
        try #require(chmod(readOnly.path, 0o500) == 0 && chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        func isLocked(_ u: URL) -> Bool { var st = stat(); return lstat(u.path, &st) == 0 && st.st_flags & UInt32(UF_IMMUTABLE) != 0 }
        func hasRule(_ u: URL) -> Bool { Shell.run("/bin/ls", ["-lde", u.path]).output.contains("deny delete") }
        defer {
            for d in [root, dest, mount] {
                chflags(d.path + "/locked.txt", 0)
                _ = Shell.run("/bin/chmod", ["-N", d.path + "/rule"])
            }
        }

        let sources = [locked, rule, readOnly, long]
        for to in [dest, mount] {
            let r = run(sources, to: to)
            #expect(r.errors.isEmpty && r.pairs.map(\.1.lastPathComponent) == sources.map(\.lastPathComponent))
            #expect(isLocked(to.appendingPathComponent("locked.txt")))
            if to == dest || format != "ExFAT" { #expect(hasRule(to.appendingPathComponent("rule"))) }
            #expect(try fm.contentsOfDirectory(atPath: to.path).filter { $0.contains(".partial") }.isEmpty)
        }
    }

    /// A drive that is lost during a move: the originals of what was already copied are still there.
    @Test func moveToALostDriveKeepsTheOriginals() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(), first = root.appendingPathComponent("first.txt")
        try Data("first".utf8).write(to: first)
        for i in 0..<500 { try Data(count: 1000).write(to: src.appendingPathComponent("f\(i).bin")) }
        let control = OperationControl(), counter = ProgressCounter(), sources = [first, src]
        let move = Task.detached {
            TransferEngine.run(sources: sources, dest: mount, move: true, control: control, counter: counter)
        }
        for _ in 0..<50_000 where counter.snapshot.files < 5 { usleep(100) }
        control.pause()   // "first.txt" is copied, and most of "src" isn't
        detach(mount)
        control.resume()

        let r = await move.value
        #expect(r.pairs.isEmpty && r.errors.count == 2)
        #expect(try String(contentsOf: first, encoding: .utf8) == "first")
        #expect(try fm.contentsOfDirectory(atPath: src.path).count == 502)
    }

    /// Deleting a finished copy while the rest of the move runs keeps its original: the user took the copy for a spare one.
    @Test func moveKeepsOriginalsWhoseCopyIsGone() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let first = root.appendingPathComponent("first.txt"), folder = root.appendingPathComponent("folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for f in [first, folder.appendingPathComponent("a"), folder.appendingPathComponent("b")] { try Data("only".utf8).write(to: f) }
        for i in 0..<500 { try Data(count: 1000).write(to: src.appendingPathComponent("f\(i).bin")) }
        let control = OperationControl(), counter = ProgressCounter(), sources = [first, folder, src]
        let move = Task.detached {
            TransferEngine.run(sources: sources, dest: mount, move: true, control: control, counter: counter)
        }
        for _ in 0..<50_000 where counter.snapshot.files < 8 { usleep(100) }
        control.pause()   // the first two are copied, and most of "src" isn't
        for gone in ["first.txt", "folder.partial/a"] {   // the folder waits for its name until the drive has saved it
            try fm.removeItem(at: mount.appendingPathComponent(gone)) }
        control.resume()

        let r = await move.value
        #expect(r.errors.count == 2)   // one for each item that left something behind
        #expect(r.pairs.map(\.0) == [folder, src])
        #expect(try String(contentsOf: first, encoding: .utf8) == "only")
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == ["a"])
        #expect(!fm.fileExists(atPath: src.path))
    }

    /// Pause holds the deletion of the originals too, in the middle of a folder.
    @Test func pauseHoldsDeletingTheOriginals() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        for i in 0..<2000 { fm.createFile(atPath: src.path + "/f\(i)", contents: nil) }
        let first = root.appendingPathComponent("first.txt"), control = OperationControl(), src = src
        try Data("x".utf8).write(to: first)
        let move = Task.detached {
            TransferEngine.run(sources: [first, src], dest: mount, move: true, control: control, counter: ProgressCounter())
        }
        for _ in 0..<50_000 where fm.fileExists(atPath: first.path) { usleep(100) }
        control.pause()   // now "src" is being deleted, the folder itself last
        let there = fm.fileExists(atPath: src.path)
        usleep(300_000)
        #expect(fm.fileExists(atPath: src.path) == there)
        control.resume()
        let r = await move.value
        #expect(r.errors.isEmpty && !fm.fileExists(atPath: src.path))
    }

    /// A move to another drive deletes only what it copied: a folder it couldn't read stays at the source, with
    /// its parents, and the move says so.
    @Test func moveBetweenDrivesKeepsWhatItCouldNotCopy() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let locked = src.appendingPathComponent("sub")
        #expect(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755) }

        let r = run([src], to: mount, move: true)
        #expect(r.errors.count == 2)   // couldn't read "sub"; source not fully removed
        #expect(try fm.destinationOfSymbolicLink(atPath: mount.appendingPathComponent("src/link").path) == "sub/a.txt")
        #expect(!FileNaming.occupied(src.appendingPathComponent("link").path))   // copied, so removed
        chmod(locked.path, 0o755)
        #expect(try String(contentsOf: locked.appendingPathComponent("a.txt"), encoding: .utf8) == "hello")
    }

    /// A file saved again while a move to another drive runs keeps its original: only the old version was copied.
    @Test func moveBetweenDrivesKeepsFilesSavedMeanwhile() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        for i in 0..<500 { try Data(count: 1000).write(to: src.appendingPathComponent("f\(i).bin")) }

        let control = OperationControl(), counter = ProgressCounter(), sources = [src]
        let move = Task.detached {
            TransferEngine.run(sources: sources, dest: mount, move: true, control: control, counter: counter)
        }
        for _ in 0..<50_000 where counter.snapshot.files < 5 { usleep(100) }
        control.pause()   // hundreds of files are left, so nothing is deleted yet
        let out = mount.appendingPathComponent("src")
        let saved = try #require(try fm.contentsOfDirectory(atPath: out.path + ".partial").first { $0.hasSuffix(".bin") })
        try Data("new".utf8).write(to: src.appendingPathComponent(saved), options: .atomic)
        control.resume()

        let r = await move.value
        #expect(r.errors.count == 1)   // says something was left behind
        #expect(try String(contentsOf: src.appendingPathComponent(saved), encoding: .utf8) == "new")
        #expect(try fm.contentsOfDirectory(atPath: src.path) == [saved])   // everything else did move
        #expect(try fm.contentsOfDirectory(atPath: out.path).count == 502)
    }

    /// Same-named sources pasted together (from search results, say) each get their own name.
    @Test func sameNamedSourcesGetFreeNames() throws {
        defer { try? fm.removeItem(at: root) }
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other.appendingPathComponent("src"), withIntermediateDirectories: true)
        try Data("other".utf8).write(to: other.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: other.appendingPathComponent("src/b.txt"))

        let files = run([src.appendingPathComponent("sub/a.txt"), other.appendingPathComponent("a.txt")], to: dest)
        #expect(files.errors.isEmpty)
        #expect(try String(contentsOf: dest.appendingPathComponent("a.txt"), encoding: .utf8) == "hello")
        #expect(try String(contentsOf: dest.appendingPathComponent("a (copy).txt"), encoding: .utf8) == "other")

        let folders = run([src, other.appendingPathComponent("src")], to: dest)
        #expect(folders.errors.isEmpty)
        #expect(fm.fileExists(atPath: dest.appendingPathComponent("src/sub/a.txt").path))
        #expect(fm.fileExists(atPath: dest.appendingPathComponent("src (copy)/b.txt").path))
    }

    /// When a planned name is taken before the item gets it, that item gets another one, without deleting or merging
    /// into what took it. On a case-insensitive disk "A.txt" is free while planning but taken once "a.txt" is
    /// copied, which makes that race repeatable.
    @Test func nameTakenMeanwhileIsLeftAlone() throws {
        defer { try? fm.removeItem(at: root) }
        guard FileNaming.occupied(src.appendingPathComponent("SUB").path) else { return }   // case-sensitive disk
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other.appendingPathComponent("SRC"), withIntermediateDirectories: true)
        try Data("other".utf8).write(to: other.appendingPathComponent("A.txt"))
        try Data("b".utf8).write(to: other.appendingPathComponent("SRC/b.txt"))

        let files = run([src.appendingPathComponent("sub/a.txt"), other.appendingPathComponent("A.txt")], to: dest)
        #expect(files.errors.isEmpty && files.pairs.map(\.1.lastPathComponent) == ["a.txt", "A (copy).txt"])
        #expect(try String(contentsOf: dest.appendingPathComponent("a.txt"), encoding: .utf8) == "hello")
        #expect(try String(contentsOf: dest.appendingPathComponent("A (copy).txt"), encoding: .utf8) == "other")

        let folders = run([src, other.appendingPathComponent("SRC")], to: dest)
        #expect(folders.errors.isEmpty && folders.pairs.last?.1.lastPathComponent == "SRC (copy)")
        #expect(fm.fileExists(atPath: dest.appendingPathComponent("src/sub/a.txt").path))
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent("src/b.txt").path))
    }

    /// A copied app must still end in ".app" to open; a plain folder with a dot in its name has no ending to keep.
    @Test func copiedAppStaysAnApp() throws {
        defer { try? fm.removeItem(at: root) }
        let app = dest.appendingPathComponent("Foo.app"), folder = dest.appendingPathComponent("v1.2")
        for u in [app, folder] { try fm.createDirectory(at: u, withIntermediateDirectories: true) }
        #expect(run([app, folder], to: dest).pairs.map(\.1.lastPathComponent) == ["Foo (copy).app", "v1.2 (copy)"])
    }

    /// A file that can't be read is reported and the rest is still copied. A move keeps the original of that file.
    @Test func unreadableFileDoesNotStopTheRest() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let bad = src.appendingPathComponent("bad.txt")
        try Data("bad".utf8).write(to: bad)
        #expect(chmod(bad.path, 0) == 0)

        let copy = run([src], to: dest)
        #expect(copy.errors.count == 1 && copy.errors[0].contains("“bad.txt”"))
        #expect(try fm.subpathsOfDirectory(atPath: dest.path).sorted() == ["src", "src/link", "src/sub", "src/sub/a.txt"])

        let move = run([src], to: mount, move: true)
        #expect(move.errors.count == 2)   // couldn't read bad.txt; source not fully removed
        #expect(try String(contentsOf: mount.appendingPathComponent("src/sub/a.txt"), encoding: .utf8) == "hello")
        #expect(try fm.subpathsOfDirectory(atPath: src.path) == ["bad.txt"])
        #expect(chmod(bad.path, 0o644) == 0)
        #expect(try String(contentsOf: bad, encoding: .utf8) == "bad")
    }

    /// A copy that can't fit is refused before anything is written.
    @Test func refusesCopyThatDoesNotFit() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        for i in 0..<10 { try Data(count: 4_000_000).write(to: src.appendingPathComponent("f\(i).bin")) }
        let counter = ProgressCounter()
        let r = TransferEngine.run(sources: [src], dest: mount, move: true, control: OperationControl(), counter: counter)
        #expect(r.pairs.isEmpty && r.errors.count == 1 && counter.snapshot.bytes == 0)
        #expect(!FileNaming.occupied(mount.appendingPathComponent("src").path))
    }

    /// When something else fills the disk during a copy, no other file can do better, so the unfinished item is removed
    /// instead of skipping file by file.
    @Test func fullDiskStopsTheItem() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        for i in 0..<500 { try Data(count: 20_000).write(to: src.appendingPathComponent("f\(i).bin")) }
        let control = OperationControl(), counter = ProgressCounter(), sources = [src]
        let move = Task.detached {
            TransferEngine.run(sources: sources, dest: mount, move: true, control: control, counter: counter)
        }
        for _ in 0..<50_000 where counter.snapshot.files < 5 { usleep(100) }
        control.pause()
        #expect(Shell.run("/bin/dd", ["if=/dev/zero", "of=\(mount.path)/filler", "bs=4k"]).status != 0)   // until it's full
        control.resume()
        let r = await move.value
        #expect(r.pairs.isEmpty && r.errors.count == 1)
        #expect(!FileNaming.occupied(mount.appendingPathComponent("src").path))
        #expect(try fm.contentsOfDirectory(atPath: src.path).count == 502)   // nothing was taken from the source
    }

    /// Stop removes the unfinished copy, locked files in it too. The originals keep their lock.
    @Test func stopRemovesLockedCopies() async throws {
        defer { try? fm.removeItem(at: root) }
        for i in 0..<2000 { try Data("x".utf8).write(to: src.appendingPathComponent("f\(i).txt")) }
        let locked = (0..<2000).filter { $0 % 100 == 0 }.map { src.path + "/f\($0).txt" }
        for f in locked { #expect(chflags(f, UInt32(UF_IMMUTABLE)) == 0) }
        defer { for f in locked { chflags(f, 0) } }
        let control = OperationControl(), counter = ProgressCounter(), sources = [src], to = dest
        let copy = Task.detached {
            TransferEngine.run(sources: sources, dest: to, move: false, control: control, counter: counter)
        }
        for _ in 0..<50_000 where counter.snapshot.files < 1000 { usleep(100) }
        control.cancel()
        #expect(await copy.value.pairs.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: dest.path).isEmpty)
        #expect(chmod(locked[0], 0o600) != 0)   // still locked
    }

    /// While a copy runs, the Mac is asked to stay awake; not while it's paused or after it ends.
    @MainActor @Test func copyKeepsTheMacAwake() async throws {
        defer { try? fm.removeItem(at: root) }
        _ = NSApplication.shared
        let op = FileOperation(sources: [src], destination: dest, move: false)
        op.control.pause()   // holds the worker, so the copy can't end during the check
        op.start()
        let ours = "pid \(ProcessInfo.processInfo.processIdentifier)("
        #expect(Shell.run("/usr/bin/pmset", ["-g", "assertions"]).output.split(separator: "\n").contains { $0.contains(ours) && $0.contains("Working on files") })
        op.pause()
        #expect(op.activity == nil)
        op.resume()
        #expect(op.activity != nil)
        try await waitFor("the copy") { op.phase == .finished }
        #expect(op.activity == nil)
    }

    /// Paused copies, more than there are processor cores, don't hold up other background work such as loading folders.
    @MainActor @Test func pausedCopiesLeaveFoldersLoading() async throws {
        defer { try? fm.removeItem(at: root) }
        _ = NSApplication.shared
        let ops = (0..<ProcessInfo.processInfo.activeProcessorCount + 2).map { _ in FileOperation(sources: [src], destination: dest, move: false) }
        let controls = ops.map(\.control), start = Date()
        for op in ops { op.control.pause(); op.start() }
        defer { ops.forEach { $0.cancel() } }
        // If they do, waitFor can't time out either: let the copies go, so that this fails instead of hanging.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { controls.forEach { $0.cancel() } }
        let tab = TabModel(location: .folder(src), window: nil)
        tab.start()
        defer { tab.close() }
        try await waitFor("the folder") { !tab.items.isEmpty }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    /// Compressing several items keeps Finder tags, packs links as links, and leaves no temporary copies behind.
    @MainActor @Test func compressingSeveralKeepsTags() async throws {
        defer { try? fm.removeItem(at: root) }
        let tag = "com.apple.metadata:_kMDItemUserTags", a = src.appendingPathComponent("-m"), locked = src.appendingPathComponent("sub/a.txt")
        try Data("m".utf8).write(to: a)
        #expect(setxattr(a.path, tag, "red", 3, 0, 0) == 0)
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }
        let tab = TabModel(location: .folder(src), window: nil), zip = src.appendingPathComponent("Archive.zip")
        tab.compress([a, src.appendingPathComponent("sub"), src.appendingPathComponent("link")])
        try await waitFor("the archive") { fm.fileExists(atPath: zip.path) }
        #expect(Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, dest.path]).status == 0)
        #expect(try fm.subpathsOfDirectory(atPath: dest.path).sorted() == ["-m", "link", "sub", "sub/a.txt"])
        #expect(getxattr(dest.path + "/-m", tag, nil, 0, 0, 0) == 3)
        #expect(try fm.destinationOfSymbolicLink(atPath: dest.path + "/link") == "sub/a.txt")
    }

    /// A named pipe or a socket is left out, for one item and for several: ditto waits for a pipe's data forever, and
    /// fails on a socket.
    @MainActor @Test(arguments: [["sub"], ["sub", "link"]], ["pipe", "socket"])
    func compressingLeavesOut(_ names: [String], _ special: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let sub = src.appendingPathComponent("sub")
        let made = special == "pipe" ? Shell.run("/usr/bin/mkfifo", ["x"], cwd: sub)
            : Shell.run("/usr/bin/perl", ["-MIO::Socket::UNIX", "-e", "IO::Socket::UNIX->new(Local => 'x', Listen => 1) or die $!"], cwd: sub)
        #expect(made.status == 0 && fm.fileExists(atPath: sub.path + "/x"), "\(made.output)")
        let tab = TabModel(location: .folder(src), window: nil)
        let zip = src.appendingPathComponent(names.count == 1 ? "sub.zip" : "Archive.zip")
        tab.compress(names.map { src.appendingPathComponent($0) })
        try await waitFor("the archive") { fm.fileExists(atPath: zip.path) }
        #expect(Shell.run("/usr/bin/ditto", ["-x", "-k", zip.path, dest.path]).status == 0)
        #expect(try fm.subpathsOfDirectory(atPath: dest.path).sorted() == (names + ["sub/a.txt"]).sorted())
    }

    /// A folder that can't be read stops Compress with a message: ditto and zip leave out what's in it without an error.
    @MainActor @Test func compressingReportsUnreadableFolder() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try await Task.detached { try attachDrive(format: "HFS+") }.value   // slow, so not on the main thread
        defer { detach(mount) }
        let closed = mount.appendingPathComponent("d/closed")
        try fm.createDirectory(at: closed, withIntermediateDirectories: true)
        for n in ["d/closed/a", "d/z", "z"] { try Data(n.utf8).write(to: mount.appendingPathComponent(n)) }
        #expect(chmod(closed.path, 0) == 0)
        for (names, archive) in [(["d"], "d.zip"), (["d", "z"], "Archive.zip")] {
            let model = WindowModel(location: .folder(mount)), zip = mount.appendingPathComponent(archive)
            defer { model.activeTab.close() }
            model.activeTab.compress(names.map { mount.appendingPathComponent($0) })
            try await waitFor("an answer") { model.errorMessage != nil || fm.fileExists(atPath: zip.path) }
            #expect(model.errorMessage?.contains("closed: Permission denied") == true)
            #expect(!fm.fileExists(atPath: zip.path))
        }
    }

    /// On a drive that can't clone, the items are packed where they are: copies of them could fill this Mac's disk.
    /// `zip` does that; an archive made from copies by ditto has a __MACOSX folder.
    @MainActor @Test func compressingOnOtherDrivesMakesNoCopies() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try await Task.detached { try attachDrive(format: "ExFAT") }.value
        defer { detach(mount) }
        for n in ["-m", "b"] { try Data(n.utf8).write(to: mount.appendingPathComponent(n)) }
        let tab = TabModel(location: .folder(mount), window: nil), zip = mount.appendingPathComponent("Archive.zip")
        tab.compress(["-m", "b"].map { mount.appendingPathComponent($0) })
        try await waitFor("the archive") { fm.fileExists(atPath: zip.path) }
        #expect(Shell.run("/usr/bin/unzip", ["-Z1", zip.path]).output == "-m\nb\n")
    }

    /// More items than macOS takes in one command, which crashed the app: here, and on a drive that can't clone.
    @MainActor @Test(arguments: [false, true]) func compressingThousands(_ otherDrive: Bool) async throws {
        defer { try? fm.removeItem(at: root) }
        let dir = otherDrive ? try await Task.detached { try attachDrive(format: "HFS+") }.value : dest
        defer { if otherDrive { detach(dir) } }
        let names = (0..<4200).map { "f\($0)" }, zip = dir.appendingPathComponent("Archive.zip")
        for n in names { try Data().write(to: dir.appendingPathComponent(n)) }
        let tab = TabModel(location: .folder(dir), window: nil)
        tab.compress(names.map { dir.appendingPathComponent($0) })
        try await waitFor("the archive") { fm.fileExists(atPath: zip.path) }
        let packed = Shell.run("/usr/bin/unzip", ["-Z1", zip.path]).output.split(separator: "\n").map(String.init)
        #expect(Set(packed.filter { !$0.hasPrefix("__MACOSX") }) == Set(names))
    }

    /// Pauses `op` once `ready`, checks that it holds still, and stops it. Tight waits: the work itself is quick.
    @MainActor private func pauseAndStop(_ op: FileOperation, whilePaused: () throws -> Void = {}, _ ready: () -> Bool) async throws {
        let end = Date() + 10
        while !ready() && Date() < end { usleep(500) }
        op.pause()
        try await Task.sleep(for: .milliseconds(400))
        let held = op.counter.snapshot
        try await Task.sleep(for: .milliseconds(300))
        #expect(op.counter.snapshot.bytes == held.bytes && op.counter.snapshot.files == held.files && op.isPaused)
        try whilePaused()
        op.cancel()
        try await waitFor("the stop") { !op.isActive }
        #expect(op.phase == .cancelled && op.errors.isEmpty, "\(op.detail) \(op.errors)")
    }

    /// Compress says how far it is, also inside one big file, and Stop leaves no archive: with ditto, with ditto on
    /// clones, and with zip.
    @MainActor @Test(arguments: ["one", "several", "otherDrive"]) func stoppedCompressLeavesNothing(_ how: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let dir = how == "otherDrive" ? try await Task.detached { try attachDrive(format: "HFS+", size: "300m") }.value : dest
        defer { if how == "otherDrive" { detach(dir) } }
        let big = dir.appendingPathComponent("big"), small = dir.appendingPathComponent("a")
        #expect(Shell.run("/usr/bin/head", ["-c", "120000000", "/dev/urandom"], stdout: big).status == 0)
        try Data("a".utf8).write(to: small)
        let tab = TabModel(location: .folder(dir), window: nil)
        tab.compress(how == "one" ? [big] : [small, big])
        let op = try #require(Operations.shared.transfers.last)
        try await pauseAndStop(op) { op.counter.snapshot.bytes > 1_000_000 }
        #expect(op.totalBytes == (how == "one" ? 120_000_000 : 120_000_001) && op.doneBytes < op.totalBytes)
        // The hidden one is macOS's own, for temporary folders on another drive.
        #expect(try fm.contentsOfDirectory(atPath: dir.path).filter { !$0.hasPrefix(".") }.sorted() == ["a", "big"])
        #expect((try? fm.contentsOfDirectory(atPath: dir.path + "/.TemporaryItems/folders.\(getuid())/TemporaryItems"))?.isEmpty ?? true)
    }

    /// Until Extract is done, what's there is called "name.partial". Stop removes it, also what is locked.
    @MainActor @Test(arguments: ["zip", "tgz", "txt.gz"]) func stoppedExtractLeavesNothing(_ kind: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let archive = dest.appendingPathComponent("x.\(kind)"), many = src.appendingPathComponent("many")
        if kind == "txt.gz" {
            #expect(Shell.run("/bin/sh", ["-c", "head -c 80000000 /dev/urandom | base64 | gzip -1 > \"$0\"", archive.path]).status == 0)
        } else {
            try fm.createDirectory(at: many, withIntermediateDirectories: false)
            for i in 0..<4000 { try Data("\(i)".utf8).write(to: many.appendingPathComponent("f\(i)")) }
            let made = kind == "zip" ? Shell.run("/usr/bin/ditto", ["-c", "-k", many.path, archive.path])
                : Shell.run("/usr/bin/tar", ["-czf", archive.path, "-C", many.path, "."])
            #expect(made.status == 0)
        }
        let part = dest.appendingPathComponent(kind == "txt.gz" ? "x.txt.partial" : "x.partial")
        let tab = TabModel(location: .folder(dest), window: nil)
        tab.extract(archive)
        let op = try #require(Operations.shared.transfers.last)
        func inside() -> [String] { (try? fm.contentsOfDirectory(atPath: part.path)) ?? [] }
        try await pauseAndStop(op, whilePaused: {
            let there = try fm.contentsOfDirectory(atPath: dest.path)
            #expect(Set(there) == [part.lastPathComponent, archive.lastPathComponent])
            if let one = inside().first { #expect(chflags(part.path + "/" + one, UInt32(UF_IMMUTABLE)) == 0) }
        }) { kind == "txt.gz" ? fm.fileExists(atPath: part.path) : !inside().isEmpty }
        #expect(try fm.contentsOfDirectory(atPath: dest.path) == [archive.lastPathComponent])
    }

    /// Stopping a delete keeps the rest, and the panel says exactly how many files are gone.
    @MainActor @Test func stoppedDeleteSaysWhatIsGone() async throws {
        defer { try? fm.removeItem(at: root) }
        for d in ["d1", "d2/inner"] {
            let u = dest.appendingPathComponent(d)
            try fm.createDirectory(at: u, withIntermediateDirectories: true)
            for i in 0..<3000 { try Data().write(to: u.appendingPathComponent("f\(i)")) }
        }
        let tab = TabModel(location: .folder(dest), window: nil)
        tab.deletePermanently([dest.appendingPathComponent("d1"), dest.appendingPathComponent("d2")])
        let op = try #require(Operations.shared.transfers.last)
        try await pauseAndStop(op) { op.counter.snapshot.files > 50 }
        let left = try fm.subpathsOfDirectory(atPath: dest.path).filter { $0.contains("/f") }.count
        #expect(left > 0 && op.totalFiles == 6000 && op.doneFiles == 6000 - left)
        #expect(op.detail == "\(6000 - left) of 6000 files were already deleted and can’t be brought back. The rest was kept.")

        // What can't be deleted isn't counted.
        let locked = src.appendingPathComponent("sub/a.txt")
        #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }
        tab.deletePermanently([locked, src.appendingPathComponent("link")])
        let next = try #require(Operations.shared.transfers.last)
        try await waitFor("the end") { !next.isActive }
        #expect(next.phase == .finished && next.errors.count == 1 && next.doneFiles == 1 && fm.fileExists(atPath: locked.path))
    }

    /// List view shows the selected item in full: when the list just opened, and in rows it hasn't drawn yet.
    @MainActor @Test func listScrollsToSelectedItem() async throws {
        defer { try? fm.removeItem(at: root) }
        _ = NSApplication.shared
        for i in 1000..<2000 { try Data().write(to: src.appendingPathComponent("f\(i)")) }
        let tab = TabModel(location: .folder(src), window: nil)
        tab.viewMode = .grid
        tab.start()
        defer { tab.close() }
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 800, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MainContent(tab: tab).frame(width: 800, height: 500))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await waitFor("the folder") { !tab.isLoading }
        func table(_ v: NSView?) -> NSTableView? { v as? NSTableView ?? v?.subviews.lazy.compactMap { table($0) }.first }
        for row in [500, tab.displayedItems.count - 1] {
            tab.moveCursor(to: row, extend: false)
            tab.viewMode = .list
            try await waitFor("row \(row) to show") {
                guard let t = table(window.contentView), row < t.numberOfRows else { return false }
                let r = t.rect(ofRow: row), shown = t.visibleRect
                return r.minY > shown.minY - 1 && r.maxY < shown.maxY + 1
            }
        }
    }

    /// A file written to where it is shows its new size and date, in a list by name and by size, and keeps its place in the selection.
    @MainActor @Test func showsChangesInPlace() async throws {
        defer { try? fm.removeItem(at: root) }
        let small = src.appendingPathComponent("small.txt"), big = src.appendingPathComponent("big.txt")
        try Data(count: 10).write(to: small)
        try Data(count: 1000).write(to: big)
        let tab = TabModel(location: .folder(src), window: nil)
        tab.start()
        defer { tab.close() }
        func size(_ name: String) -> Int64? { tab.displayedItems.first { $0.name == name }?.size }
        func append(_ count: Int, to url: URL) throws {
            let h = try FileHandle(forWritingTo: url)
            try h.seekToEnd()
            try h.write(contentsOf: Data(count: count))
            try h.close()
        }
        try await waitFor("the folder") { size("small.txt") == 10 && !tab.isLoading }
        tab.selection = [try #require(tab.displayedItems.first { $0.name == "small.txt" }).url]
        try append(5, to: small)
        try await waitFor("the new size") { size("small.txt") == 15 }
        #expect(tab.selectedItems.map(\.size) == [15])

        tab.sortKey = .size
        tab.sortAscending = true
        defer { tab.sortKey = .name }
        try append(5000, to: small)
        try await waitFor("the new order") { tab.displayedItems.last?.name == "small.txt" && size("small.txt") == 5015 }

        let old = Date(timeIntervalSince1970: 1_000_000_000)
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: big.path)
        try await waitFor("the new date") { tab.displayedItems.first { $0.name == "big.txt" }?.modified == old }
    }

    /// Arrow keys that the Quick Look preview passes on move the selection behind it.
    @MainActor @Test(arguments: [ViewMode.list, .grid]) func previewKeysMoveSelection(mode: ViewMode) async throws {
        defer { try? fm.removeItem(at: root) }
        _ = NSApplication.shared
        for n in ["1.txt", "2.txt", "3.txt"] { try Data(n.utf8).write(to: dest.appendingPathComponent(n)) }
        let model = WindowModel(location: .folder(dest)), tab = model.activeTab
        tab.viewMode = mode
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BrowserWindowView(model: model))
        window.makeKeyAndOrderFront(nil)
        model.attach(window)
        model.start()
        defer { model.teardown(); window.orderOut(nil) }
        try await waitFor("the folder") { tab.displayedItems.count == 3 && !tab.isLoading }
        tab.moveCursor(to: 0, extend: false)
        if mode == .list {
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
            try await waitFor("the table") { tables(window.contentView!).contains { $0.numberOfRows == 3 && $0.selectedRow == 0 } }
            window.makeFirstResponder(tables(window.contentView!).first { $0.numberOfRows == 3 && $0.selectedRow == 0 })
        } else {
            window.makeFirstResponder(nil)
            try await waitFor("the grid") { tab.gridColumns >= 3 }
        }

        // Not in the real preview: opening it ends the test process.
        func press(_ code: UInt16, _ key: Int) throws -> Bool {
            let c = String(UnicodeScalar(key)!)
            return model.moveSelection(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad], timestamp: 0,
                                                                     windowNumber: 0, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)))
        }
        let next = mode == .list ? (125, NSDownArrowFunctionKey) : (124, NSRightArrowFunctionKey)
        let back = mode == .list ? (126, NSUpArrowFunctionKey) : (123, NSLeftArrowFunctionKey)
        for (key, name) in [(next, "2.txt"), (next, "3.txt"), (back, "2.txt")] {
            #expect(try press(UInt16(key.0), key.1))
            try await waitFor("\(name)") { tab.selectedItems.map(\.name) == [name] }
        }
        #expect(try !press(36, 13))   // Return stays with the preview
    }

    /// Changes in the folder don't restart a running search over and over: it finishes, then runs once more.
    @MainActor @Test func searchFinishesInABusyFolder() async throws {
        defer { try? fm.removeItem(at: root) }
        let tab = TabModel(location: .folder(src), window: nil)
        tab.start()
        defer { tab.close() }
        tab.beginSearch(with: "a.txt")
        let busy = Task { while !Task.isCancelled { tab.reload(); try? await Task.sleep(for: .milliseconds(50)) } }
        defer { busy.cancel() }
        try await waitFor("the result") { tab.searchResults.map(\.name) == ["a.txt"] }
    }

    /// Showing hidden files during a search finds them, and a search that hit its limit says so.
    @MainActor @Test func searchShowsWhatItLeavesOut() async throws {
        defer { try? fm.removeItem(at: root) }
        let lib = Library.shared, saved = lib.showHidden
        defer { lib.showHidden = saved }
        lib.showHidden = false
        try Data().write(to: src.appendingPathComponent(".hidden-one"))
        for i in 0..<Loader.searchLimit(fullText: false) { try Data().write(to: src.appendingPathComponent("many\(i)")) }
        let tab = TabModel(location: .folder(src), window: nil)
        tab.start()
        defer { tab.close() }
        tab.beginSearch(with: "one")
        try await waitFor("the first search") { !tab.isSearching }
        #expect(tab.displayedItems.isEmpty && tab.searchCount == "0 results")
        lib.showHidden = true
        try await waitFor("the hidden file") { tab.displayedItems.map(\.name) == [".hidden-one"] }
        #expect(tab.searchCount == "1 result")
        tab.searchText = "many"
        try await waitFor("the limit") { tab.searchCount.contains("stopped at the first") }
    }

    /// A typed location that is slow to answer doesn't pull the tab away once it was given up with Escape.
    @MainActor @Test func givenUpLocationStaysPut() async throws {
        defer { try? fm.removeItem(at: root) }
        let tab = TabModel(location: .folder(dest), window: nil)
        defer { tab.close() }
        tab.beginLocationEdit()
        tab.locationText = src.path
        tab.commitLocation()
        tab.editingLocation = false   // Escape
        try await Task.sleep(for: .milliseconds(500))
        #expect(tab.location == .folder(dest))
    }

    /// A folder deleted and made again keeps its path. The tab shows it when it comes back, and what is added later.
    @MainActor @Test func folderMadeAgainKeepsUpdating() async throws {
        defer { try? fm.removeItem(at: root) }
        let tab = TabModel(location: .folder(dest), window: nil)
        tab.start()
        defer { tab.close() }
        try await waitFor("the folder") { !tab.isLoading }
        try fm.removeItem(at: dest)
        try await waitFor("the missing folder") { tab.errorMessage != nil }
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        try await waitFor("the folder's return") { tab.errorMessage == nil && !tab.isLoading }
        for name in ["one.txt", "two.txt"] {
            try Data().write(to: dest.appendingPathComponent(name))
            try await waitFor(name) { tab.items.contains { $0.name == name } }
        }
    }

    /// An alert doesn't scroll, so a long list of errors is cut before it pushes the OK button off the screen.
    @MainActor @Test func longErrorListIsCut() {
        let model = WindowModel(location: .home)
        model.showError((1...60).map { "f\($0): failed" }.joined(separator: "\n"))
        #expect(model.errorMessage?.split(separator: "\n").count == 11)
        #expect(model.errorMessage?.hasSuffix("…and 50 more.") == true)
        model.showError("one\ntwo")
        #expect(model.errorMessage == "one\ntwo")
    }

    @Test func unreadableFolderIsReported() throws {
        defer { try? fm.removeItem(at: root) }
        let locked = src.appendingPathComponent("sub")
        #expect(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755) }
        let r = run([src], to: dest)
        #expect(r.errors.count == 1)
        #expect(r.errors.first?.contains("“sub”") == true)
    }

    /// Extract of a lone "x.gz" decompresses through gzip into a file.
    @Test func gzipToFile() throws {
        defer { try? fm.removeItem(at: root) }
        let a = src.appendingPathComponent("sub/a.txt")
        #expect(Shell.run("/usr/bin/gzip", ["-k", a.path]).status == 0)
        let out = root.appendingPathComponent("a-out.txt")
        let r = Shell.run("/usr/bin/gzip", ["-dc", a.path + ".gz"], stdout: out)
        #expect(r.status == 0)
        #expect(try String(contentsOf: out, encoding: .utf8) == "hello")
    }

    /// What Undo of a copy (or new folder, link…) moves to the Trash: the same file, edited or renamed back,
    /// but not a different file now at the path, nor a path that is empty.
    @Test func undoTrashesOnlyTheCreatedFile() throws {
        defer { try? fm.removeItem(at: root) }
        let f = dest.appendingPathComponent("made.txt"), link = dest.appendingPathComponent("link")
        try Data("one".utf8).write(to: f)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")   // a broken link still counts
        let ids = [FileIdentity(f), FileIdentity(link)]
        #expect(FileIdentity.unchanged([f, link], ids) == [f, link])

        let h = try FileHandle(forWritingTo: f); try h.seekToEnd(); try h.write(contentsOf: Data(" two".utf8)); try h.close()
        let moved = dest.appendingPathComponent("moved.txt")
        try fm.moveItem(at: f, to: moved); try fm.moveItem(at: moved, to: f)
        #expect(FileIdentity.unchanged([f], [ids[0]]) == [f])

        try fm.removeItem(at: f)
        #expect(FileIdentity.unchanged([f], [ids[0]]).isEmpty)
        try Data("someone else's".utf8).write(to: f)
        #expect(FileIdentity.unchanged([f], [ids[0]]).isEmpty)
    }

    /// A FAT drive (USB sticks, SD cards) gives a new file at a path the old one's file number.
    @Test func undoTellsFilesApartOnFAT() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(format: "MS-DOS")
        defer { detach(mount) }
        let f = mount.appendingPathComponent("photo.jpg")
        try Data("one".utf8).write(to: f)
        let id = FileIdentity(f)
        try fm.removeItem(at: f)
        try await Task.sleep(for: .milliseconds(2100))   // FAT keeps creation times to 2 seconds
        try Data("someone else's".utf8).write(to: f)
        #expect(FileIdentity.unchanged([f], [id]).isEmpty)
    }

    /// Changing only the capitals: works on a normal disk, and on a case-sensitive disk never replaces the
    /// other file that already has that name.
    @MainActor @Test func caseOnlyRenameNeverOverwrites() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(format: "Case-sensitive APFS")
        defer { detach(mount) }
        try Data("keep".utf8).write(to: mount.appendingPathComponent("README"))
        try Data("other".utf8).write(to: mount.appendingPathComponent("readme"))
        let model = WindowModel(location: .folder(mount))
        await model.activeTab.rename(mount.appendingPathComponent("readme"), to: "README")?.value
        #expect(try String(contentsOf: mount.appendingPathComponent("README"), encoding: .utf8) == "keep")
        #expect(try String(contentsOf: mount.appendingPathComponent("readme"), encoding: .utf8) == "other")
        #expect(model.errorMessage != nil)

        let notes = dest.appendingPathComponent("notes.txt")
        try Data("n".utf8).write(to: notes)
        await model.activeTab.rename(notes, to: "Notes.txt")?.value
        #expect(try fm.contentsOfDirectory(atPath: dest.path) == ["Notes.txt"])
    }

    /// A file that would lose or change its extension is renamed only once that is confirmed; a folder has none.
    @MainActor @Test func extensionChangeIsAskedAbout() async throws {
        defer { try? fm.removeItem(at: root) }
        let model = WindowModel(location: .folder(dest))
        defer { model.teardown() }
        for (from, to, kept) in [("a.txt", "b", "b.txt"), ("a.txt", "b.md", "b.txt"), ("a.tar.gz", "b", "b.tar.gz"), ("a.txt", "v1.2", "v1.2.txt"),
                                 ("a.txt", "b.TXT", nil), ("a", "b.txt", nil), ("v1.2", "v1.3", nil), ("Mr. X", "Y", nil), (".env", "env", nil)] as [(String, String, String?)] {
            let url = dest.appendingPathComponent(from)
            try Data().write(to: url)
            await model.activeTab.rename(url, to: to)?.value
            #expect(model.extensionChange?.kept == kept, "\(from) to \(to)")
            #expect(fm.fileExists(atPath: url.path) == (kept != nil), "\(from) to \(to)")
            if kept != nil { await model.activeTab.rename(url, to: to, confirmed: true)?.value }
            #expect(fm.fileExists(atPath: dest.path + "/" + to))
            model.extensionChange = nil
            try fm.removeItem(at: dest.appendingPathComponent(to))
        }
        let folder = dest.appendingPathComponent("old.stuff")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        await model.activeTab.rename(folder, to: "stuff")?.value
        #expect(model.extensionChange == nil && fm.fileExists(atPath: dest.path + "/stuff"))
    }

    /// New Document, Make Link, Compress, New Folder and a typed location read and write the disk in the background
    /// (a share that stopped answering would freeze the window), then show their result or their error.
    @MainActor @Test func createActionsFinishInTheBackground() async throws {
        defer { try? fm.removeItem(at: root) }
        let model = WindowModel(location: .folder(dest))
        defer { model.teardown() }
        let tab = model.activeTab, a = src.appendingPathComponent("sub/a.txt")
        tab.createFile(named: "note.txt")
        tab.makeLinks([a])
        tab.compress([a])
        try await waitFor("the new items") {
            Set((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []) == ["note.txt", "Link to a.txt"]
                && fm.fileExists(atPath: src.appendingPathComponent("sub/a.zip").path)
        }
        // A single file is stored by its own name, without the folder it's in.
        #expect(Shell.run("/usr/bin/unzip", ["-Z1", src.path + "/sub/a.zip"]).output.hasPrefix("a.txt\n"))
        tab.createFolder(named: "note.txt")
        try await waitFor("the name-in-use error") { model.errorMessage != nil }
        tab.beginLocationEdit()
        tab.locationText = src.path
        tab.commitLocation()
        try await waitFor("the typed folder") { tab.location == .folder(src) }
    }

    /// Undo pressed before Move to Trash has finished waits for it, then brings everything back. Runs on a disk
    /// image, whose own .Trashes takes the files, so nothing lands in your real Trash.
    @MainActor @Test func undoBeforeTrashFinishesWaitsForIt() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let files = (1...20).map { mount.appendingPathComponent("f\($0).txt") }
        for f in files { try Data("x".utf8).write(to: f) }

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(mount))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)

        model.activeTab.trash(files)
        um.undo()   // the trash runs on the main actor's next turn, so it can't have started yet
        for _ in 0..<250 where Operations.shared.running > 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(files.allSatisfy { fm.fileExists(atPath: $0.path) })
        #expect(model.errorMessage == nil)
    }

    /// A link to a folder opens the folder, in the same tab and in a new one, and counts what's in it.
    @MainActor @Test func linkToFolderOpens() async throws {
        defer { try? fm.removeItem(at: root) }
        let link = root.appendingPathComponent("shortcut")
        try fm.createSymbolicLink(at: link, withDestinationURL: src.appendingPathComponent("sub"))
        let model = WindowModel(location: .folder(root))
        defer { model.teardown() }

        model.activeTab.open([try #require(FileItem(url: link))])
        try await waitFor("the linked folder") { model.activeTab.displayedItems.map(\.name) == ["a.txt"] }
        model.newTab(.folder(link))
        try await waitFor("the new tab") { model.activeTab.displayedItems.map(\.name) == ["a.txt"] }
        #expect(Loader.search(root: try #require(model.activeTab.location.folderURL), query: "a", showHidden: false,
                              fullText: false, isCancelled: { false }).count == 1)
        #expect(Loader.folderStats(link, isCancelled: { false }).items == 1)
        model.activeTab.go(to: .folder(link))   // the folder it's in: Back must not lead to that same folder
        try await waitFor("the same folder") { !model.activeTab.isLoading }
        #expect(!model.activeTab.canGoBack)
        try Data("b".utf8).write(to: src.appendingPathComponent("sub/b.txt"))   // the real folder is the one watched
        try await waitFor("the new file") { model.activeTab.displayedItems.count == 2 }
    }

    /// Extract Here passes the archive's "downloaded" mark on, to read-only files too, but not through a link.
    @MainActor @Test func extractKeepsDownloadMark() async throws {
        defer { try? fm.removeItem(at: root) }
        let mark = "com.apple.quarantine", value = "0083;00000000;Safari;"
        func marked(_ u: URL) -> Bool { getxattr(u.path, mark, nil, 0, 0, XATTR_NOFOLLOW) > 0 }
        let outside = root.appendingPathComponent("outside.txt"), tool = src.appendingPathComponent("tool")
        try Data("o".utf8).write(to: outside)
        try Data("t".utf8).write(to: tool)
        #expect(chmod(tool.path, 0o555) == 0)
        try fm.createSymbolicLink(at: src.appendingPathComponent("out"), withDestinationURL: outside)
        let tgz = dest.appendingPathComponent("dl.tgz"), gz = dest.appendingPathComponent("a.txt.gz")
        #expect(Shell.run("/usr/bin/tar", ["-czf", tgz.path, "-C", root.path, "src"]).status == 0)
        #expect(Shell.run("/usr/bin/gzip", ["-c", src.path + "/sub/a.txt"], stdout: gz).status == 0)

        _ = NSApplication.shared
        for archive in [tgz, gz] {
            #expect(setxattr(archive.path, mark, value, value.utf8.count, 0, 0) == 0)
            let window = NSWindow()
            let model = WindowModel(location: .folder(dest))
            model.attach(window)
            defer { model.teardown() }
            model.activeTab.extract(archive)
            try await waitFor("the extraction") { window.undoManager?.canUndo == true }
        }
        let out = dest.appendingPathComponent("dl/src")   // "src" isn't named like the archive, so it isn't unwrapped
        for u in [out, out.appendingPathComponent("sub/a.txt"), out.appendingPathComponent("tool"), dest.appendingPathComponent("a.txt")] {
            #expect(marked(u), "\(u.lastPathComponent)")
        }
        #expect(try fm.attributesOfItem(atPath: out.path + "/tool")[.posixPermissions] as? Int == 0o555)
        #expect(!marked(outside))
    }

    /// Extract Here names the files that are damaged in a zip. When the check gives up it doesn't call the zip damaged, since
    /// good ones can do that too. The odd archive name must reach the check as it is.
    @MainActor @Test func extractReportsDamagedZip() async throws {
        defer { try? fm.removeItem(at: root) }
        let good = dest.appendingPathComponent("a1.zip"), bad = dest.appendingPathComponent("it's a[1] $HOME.zip")
        let worse = dest.appendingPathComponent("worse.zip")
        try Data("hello".utf8).write(to: src.appendingPathComponent("æ.txt"))
        #expect(Shell.run("/usr/bin/zip", ["-0", "-q", good.path, "æ.txt"], cwd: src).status == 0)
        _ = NSApplication.shared
        var bytes = try Data(contentsOf: good)
        bytes.replaceSubrange(try #require(bytes.range(of: Data("hello".utf8))), with: Data("hellp".utf8))
        try bytes.write(to: bad)
        bytes[18] |= 128   // the size in the file's own header: tar looks for more than there is, and gives up
        try bytes.write(to: worse)
        for (archive, end) in [(good, nil), (bad, ":\næ.txt"), (worse, "“worse.zip” was extracted, but it couldn’t be checked completely. Some files may be wrong or incomplete.")] {
            let window = NSWindow(), model = WindowModel(location: .folder(dest))
            model.attach(window)
            defer { model.teardown() }
            model.activeTab.extract(archive)
            try await waitFor("the extraction") { window.undoManager?.canUndo == true }
            #expect(end.map { model.errorMessage?.hasSuffix($0) == true } ?? (model.errorMessage == nil), "\(model.errorMessage ?? "no message")")
            #expect(fm.fileExists(atPath: archive.deletingPathExtension().path + "/æ.txt"))
        }
    }

    /// Extract Here: an archive holding one folder of its own name unpacks as that folder, not inside a second one.
    /// Anything else stays as it was: an app in it ("Foo.app" in "Foo") must keep its name to stay an app.
    @Test func extractUnwrapsOnlyASingleFolder() throws {
        defer { try? fm.removeItem(at: root) }
        let proj = dest.appendingPathComponent("proj"), app = dest.appendingPathComponent("Foo")
        let two = dest.appendingPathComponent("two"), file = dest.appendingPathComponent("file")
        try fm.createDirectory(at: proj.appendingPathComponent("proj"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: proj.appendingPathComponent("proj/readme.txt"))
        try fm.createDirectory(at: app.appendingPathComponent("Foo.app/Contents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: two.appendingPathComponent("a"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: two.appendingPathComponent("b.txt"))
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file.appendingPathComponent("only.txt"))
        for out in [proj, app, two, file] { TabModel.unwrapSingleFolder(out) }
        #expect(try fm.contentsOfDirectory(atPath: proj.path) == ["readme.txt"])
        #expect(try fm.contentsOfDirectory(atPath: app.path) == ["Foo.app"])
        #expect(try Set(fm.contentsOfDirectory(atPath: two.path)) == ["a", "b.txt"])
        #expect(try fm.contentsOfDirectory(atPath: file.path) == ["only.txt"])
        #expect(try fm.contentsOfDirectory(atPath: dest.path).sorted() == ["Foo", "file", "proj", "two"])   // nothing left over
    }

    /// A move to a link of the folder the item is already in leaves it there, instead of renaming it "a 2.txt". A tab
    /// opened through a link shows the link's path until the folder has loaded.
    @Test func moveThroughLinkToItsOwnFolderStaysPut() throws {
        defer { try? fm.removeItem(at: root) }
        let sub = src.appendingPathComponent("sub"), link = root.appendingPathComponent("sublink")
        try fm.createSymbolicLink(at: link, withDestinationURL: sub)
        let r = run([sub.appendingPathComponent("a.txt")], to: link, move: true)
        #expect(r.errors.isEmpty && r.pairs.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: sub.path) == ["a.txt"])
    }

    /// Opening a folder that is slow to answer (a share whose server is busy or gone) doesn't hold up the window.
    /// A pipe stands in for it: opening one waits for a writer.
    @MainActor @Test func slowFolderDoesNotHoldUpTheWindow() async throws {
        defer { try? fm.removeItem(at: root) }
        let slow = root.appendingPathComponent("slow")
        #expect(mkfifo(slow.path, 0o600) == 0)
        let writer = Task.detached {   // ends the wait after 2 s, so nothing is left blocked
            try? await Task.sleep(for: .seconds(2))
            let fd = open(slow.path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 { close(fd) }
        }
        let tab = TabModel(location: .folder(slow), window: nil)
        let start = Date()
        tab.start()
        let waited = Date().timeIntervalSince(start)
        tab.close()
        await writer.value
        #expect(waited < 1)
    }

    /// Undo of New Folder trashes the folder, but the menu still names New Folder: "Redo Move to Trash" would say the
    /// opposite of what Redo does. On a disk image, so nothing lands in your Trash.
    @MainActor @Test func undoOfNewFolderKeepsItsName() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(mount))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)
        let folder = mount.appendingPathComponent("new")

        model.activeTab.createFolder(named: "new")
        try await waitFor("the undo step") { um.canUndo }
        um.undo()
        #expect(um.redoMenuItemTitle == "Redo New Folder")
        try await waitFor("the trash") { !fm.fileExists(atPath: folder.path) }
        um.redo()
        #expect(um.undoMenuItemTitle == "Undo New Folder")
        try await waitFor("the folder back") { fm.fileExists(atPath: folder.path) }
    }

    /// Recent keeps the cloud folders kept in ~/Library (iCloud Drive, OneDrive…) and puts the newest first. The rest
    /// of ~/Library, hidden items and node_modules stay out.
    @Test func recentKeepsCloudFilesNewestFirst() {
        let tag = "   kMDItemLastUsedDate = "
        let output = [
            "/Users/u/Documents/old note.txt\(tag)2026-01-02 10:00:00 +0000",
            "/Users/u/Library/CloudStorage/OneDrive/plan.docx\(tag)2026-03-01 09:00:00 +0000",
            "/Users/u/Library/Mobile Documents/com~apple~CloudDocs/list.txt\(tag)2026-02-01 09:00:00 +0000",
            "/Users/u/Library/Caches/x.db\(tag)2026-04-01 09:00:00 +0000",
            "/Users/u/.config/y\(tag)2026-04-01 09:00:00 +0000",
            "/Users/u/site/node_modules/pkg/index.js\(tag)2026-04-01 09:00:00 +0000",
            "/Users/u/Music/Library/song.mp3\(tag)2026-01-01 09:00:00 +0000",
            "/Users/u/no-date.txt\(tag)(null)",
        ].joined(separator: "\n")
        #expect(Loader.recentPaths(output, home: "/Users/u", limit: 10).map(\.0) == [
            "/Users/u/Library/CloudStorage/OneDrive/plan.docx",
            "/Users/u/Library/Mobile Documents/com~apple~CloudDocs/list.txt",
            "/Users/u/Documents/old note.txt",
            "/Users/u/Music/Library/song.mp3",
        ])
        #expect(Loader.recentPaths(output, home: "/Users/u", limit: 2).count == 2)
    }

    /// A pipe has no data to copy, and reading one waits for a writer, maybe forever: it's refused instead.
    @Test func refusesToCopyAPipe() async throws {
        defer { try? fm.removeItem(at: root) }
        let pipe = src.appendingPathComponent("pipe"), target = dest
        #expect(mkfifo(pipe.path, 0o600) == 0)
        let copy = Task.detached {
            TransferEngine.run(sources: [pipe], dest: target, move: false, control: OperationControl(), counter: ProgressCounter())
        }
        // A copy that reads the pipe waits here; a writer that comes and goes lets it end, and the test fail.
        let writer = Task.detached {
            guard (try? await Task.sleep(for: .seconds(3))) != nil else { return }
            let fd = open(pipe.path, O_WRONLY | O_NONBLOCK)
            if fd >= 0 { close(fd) }
        }
        let r = await copy.value
        writer.cancel()
        #expect(r.errors.count == 1)
        #expect(try fm.contentsOfDirectory(atPath: target.path).isEmpty)
    }

    /// Cancelling the caller reaches work run with `inBackground`; a plain detached task never hears of it.
    @Test func backgroundWorkHearsCancel() async {
        let caller = Task {
            await inBackground { () -> Bool in
                for _ in 0..<2000 where !Task.isCancelled { usleep(1000) }
                return Task.isCancelled
            }
        }
        caller.cancel()
        #expect(await caller.value)
    }

    /// A toast's Undo button undoes the latest step, so the toast for a Move to Trash shows only while that's still
    /// the latest, and goes as soon as something newer can be undone. On a disk image, so nothing lands in your Trash.
    @MainActor @Test func trashToastOnlyWhileItsStepIsLatest() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let a = mount.appendingPathComponent("a.txt"), b = mount.appendingPathComponent("b.txt"), c = mount.appendingPathComponent("c.txt")
        for f in [a, b, c] { try Data("x".utf8).write(to: f) }

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(mount))
        model.attach(window)
        defer { model.teardown() }
        let tab = model.activeTab

        let first = tab.trash([a])
        await tab.rename(b, to: "b2.txt")?.value   // newer than the trash, which may still be running
        await first?.value
        #expect(model.toast == nil)

        await tab.trash([c])?.value
        #expect(model.toast?.message == "“c.txt” moved to trash")
        tab.createFolder(named: "new")   // its undo step is added a moment later
        try await waitFor("the newer step") { model.toast == nil }
    }

    /// Stands in for a drive without a Trash. A disk image can't: macOS makes a Trash on every one it can write to.
    private final class NoTrash: FileManager {
        override func trashItem(at url: URL, resultingItemURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
            throw CocoaError(.featureUnsupported)
        }
    }

    /// Move to Trash on a drive without one asks to delete permanently, and deletes nothing itself.
    @MainActor @Test func trashOnDriveWithoutOneAsksToDelete() async throws {
        defer { try? fm.removeItem(at: root) }
        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(src))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)
        let tab = model.activeTab, noTrash = NoTrash(), f = src.appendingPathComponent("sub/a.txt")

        await tab.trash([f], fm: noTrash)?.value
        #expect(model.deletePrompt && model.deleteNoTrash && model.deleteURLs == [f])
        #expect(model.errorMessage == nil && !um.canUndo && fm.fileExists(atPath: f.path))

        // A prompt that is already open keeps its items: this one is reported as an error instead.
        let other = [root.appendingPathComponent("other")]
        model.confirmDeletePermanently(other)
        await tab.trash([f], fm: noTrash)?.value
        #expect(model.deleteURLs == other && !model.deleteNoTrash && model.errorMessage != nil)

        // Undo (no toast) only reports the error: a folder it made may hold newer files by now.
        model.deletePrompt = false
        model.errorMessage = nil
        await tab.trash([f], toast: false, fm: noTrash)?.value
        #expect(!model.deletePrompt && model.errorMessage != nil)
    }

    /// A read-only disk has no Trash either, but can't delete: an error, also for the other items trashed with it.
    @MainActor @Test func trashOnReadOnlyDiskIsAnError() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = root.appendingPathComponent("drive"), f = mount.appendingPathComponent("a.txt")
        defer { detach(mount) }
        // In the background, so the other tests on the main thread don't time out meanwhile.
        let attached = try await Task.detached {
            _ = try attachDrive()
            try Data("x".utf8).write(to: f)
            detach(mount)
            return Shell.run("/usr/bin/hdiutil", ["attach", root.path + "/drive.dmg", "-readonly", "-mountpoint", mount.path, "-nobrowse"])
        }.value
        try #require(attached.status == 0, "\(attached.output)")

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(mount))
        model.attach(window)
        defer { model.teardown() }

        await model.activeTab.trash([f])?.value
        #expect(!model.deletePrompt && model.errorMessage != nil)
        model.errorMessage = nil
        await model.activeTab.trash([src, f], fm: NoTrash())?.value
        #expect(!model.deletePrompt && model.errorMessage != nil && fm.fileExists(atPath: src.path))
    }

    // MARK: Name clashes. On a disk image, whose Trash goes with it.

    /// Answers every clash with `answer` and notes what was asked.
    private final class Answers: @unchecked Sendable {
        var asked: [Clash] = []
        let answer: (Clash) -> ClashAnswer, forAll: Bool
        init(forAll: Bool = false, _ answer: @escaping (Clash) -> ClashAnswer) { self.answer = answer; self.forAll = forAll }
        var resolve: ClashResolver { { self.asked.append($0); return (self.answer($0), self.forAll) } }
    }

    private func write(_ text: String, _ u: URL) throws {
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
    }
    private func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }
    private func names(_ u: URL) throws -> [String] { try fm.contentsOfDirectory(atPath: u.path).filter { !$0.hasPrefix(".T") && $0 != ".fseventsd" }.sorted() }

    /// Replace: the old file goes to the drive's Trash, or is deleted where there is none, which the question says.
    @Test(arguments: ["APFS", "ExFAT"], [true, false]) func replaceClearsTheOldFileAway(_ format: String, _ trash: Bool) throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(format: format)
        defer { detach(mount) }
        let f = mount.appendingPathComponent("a.txt"), g = mount.appendingPathComponent("sub/a.txt")
        try write("old", f)
        try write("old too", g)
        let answers = Answers { _ in .replace }, fm2 = trash ? fm : NoTrash()
        // One from another drive (copied), one from this one (renamed).
        for (src, dest, move) in [(src.appendingPathComponent("sub/a.txt"), mount, false), (f, g.deletingLastPathComponent(), true)] {
            let r = TransferEngine.run(sources: [src], dest: dest, move: move, resolve: answers.resolve, fm: fm2,
                                       control: OperationControl(), counter: ProgressCounter())
            #expect(r.errors.isEmpty && r.pairs.count == 1 && r.replaced.count == (trash ? 1 : 0))
            if trash { #expect(text(r.replaced[0].1) == (move ? "old too" : "old")) }
        }
        #expect(try text(g) == "hello" && names(mount) == ["sub"] && names(g.deletingLastPathComponent()) == ["a.txt"])
        #expect(answers.asked.count == 2 && answers.asked.allSatisfy { $0.deletes == !trash && $0.explanation.contains("for good") == !trash })
    }

    /// Until the new file is complete, the old one stays as it was.
    @Test func stoppedReplaceKeepsTheOldFile() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive(size: "300m")
        defer { detach(mount) }
        let big = src.appendingPathComponent("big.bin"), old = mount.appendingPathComponent("big.bin")
        try Data(count: 200_000_000).write(to: big)
        try write("old", old)
        let control = OperationControl(), counter = ProgressCounter(), resolve = Answers { _ in .replace }.resolve
        let copy = Task.detached {
            TransferEngine.run(sources: [big], dest: mount, move: false, resolve: resolve, fm: NoTrash(), control: control, counter: counter)
        }
        while counter.snapshot.bytes == 0 { usleep(100) }
        control.pause()
        #expect(text(old) == "old")
        control.cancel()
        let r = await copy.value
        #expect(r.stopped && r.pairs.isEmpty)
        #expect(try text(old) == "old" && names(mount) == ["big.bin"])
    }

    /// Merge moves what is new and asks only about files in both; a skipped one stays where it was, with its folders.
    @Test(arguments: [true, false]) func mergeMovesIntoTheExistingFolder(_ otherDrive: Bool) throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let from = (otherDrive ? root : mount.appendingPathComponent("from")).appendingPathComponent("x"), to = mount.appendingPathComponent("x")
        for (name, body) in [("both.txt", "new"), ("skip/both.txt", "new"), ("deep/er/new.txt", "new"), ("only/new.txt", "new"), (".DS_Store", "f")] {
            try write(body, from.appendingPathComponent(name))
        }
        for name in ["both.txt", "skip/both.txt", "deep/er/old.txt", ".DS_Store"] { try write("old", to.appendingPathComponent(name)) }
        let answers = Answers { $0.canMerge ? .merge : $0.existing.path.contains("skip/") ? .skip : .replace }
        let r = TransferEngine.run(sources: [from], dest: mount, move: true, resolve: answers.resolve, control: OperationControl(), counter: ProgressCounter())
        #expect(r.errors.isEmpty && r.skipped == 1 && r.replaced.count == 1)
        #expect(answers.asked.map(\.existing.lastPathComponent) == ["x", "both.txt", "both.txt"])
        let texts = ["both.txt", "skip/both.txt", "deep/er/old.txt", "deep/er/new.txt", "only/new.txt", ".DS_Store"].map { text(to.appendingPathComponent($0)) }
        #expect(texts == ["new", "old", "old", "new", "new", "old"])
        #expect(try fm.subpathsOfDirectory(atPath: from.path).sorted() == [".DS_Store", "skip", "skip/both.txt"])
        #expect(r.removedFolders.map(\.0.lastPathComponent) == ["er", "deep"])
    }

    /// Replacing or merging into a folder that holds the item itself would lose it, whatever the answer. A file is never
    /// asked to replace itself.
    @Test func neverReplacesWhatIsBeingMoved() throws {
        defer { try? fm.removeItem(at: root) }
        let inner = dest.appendingPathComponent("same/same")
        try write("x", inner.appendingPathComponent("x.txt"))
        let answers = Answers { _ in .replace }
        let r = TransferEngine.run(sources: [inner], dest: dest, move: true, resolve: answers.resolve, control: OperationControl(), counter: ProgressCounter())
        #expect(r.errors.isEmpty && answers.asked.map(\.choices.count) == [3])
        #expect(text(dest.appendingPathComponent("same (2)/x.txt")) == "x")
        let copy = TransferEngine.run(sources: [src], dest: root, move: false, resolve: answers.resolve, control: OperationControl(), counter: ProgressCounter())
        #expect(copy.pairs.first?.1.lastPathComponent == "src (copy)" && answers.asked.count == 1)
    }

    /// "For all" asks once. Two sources with one name never replace each other, also when only the case differs.
    @Test func oneAnswerForAll() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        for n in ["a.txt", "b.txt"] { try write("old", mount.appendingPathComponent(n)) }
        let sources = ["1/a.txt", "2/A.txt", "2/b.txt"].map { root.appendingPathComponent($0) }
        for s in sources { try write(s.path, s) }
        let answers = Answers(forAll: true) { _ in .replace }
        let r = TransferEngine.run(sources: sources, dest: mount, move: false, resolve: answers.resolve, control: OperationControl(), counter: ProgressCounter())
        #expect(r.errors.isEmpty && answers.asked.count == 1 && r.replaced.count == 2)
        #expect(Set(try names(mount).compactMap { text(mount.appendingPathComponent($0)) }) == Set(sources.map(\.path)))
    }

    /// A second folder of the same name doesn't replace the one the first was just merged into.
    @Test func mergedFolderIsNotReplaced() throws {
        defer { try? fm.removeItem(at: root) }
        let one = root.appendingPathComponent("1/x"), two = root.appendingPathComponent("2/x")
        try write("1", one.appendingPathComponent("a.txt"))
        try write("2", two.appendingPathComponent("a.txt"))
        try write("old", dest.appendingPathComponent("x/old.txt"))
        let answers = Answers { $0.source == one ? .merge : .replace }
        let r = TransferEngine.run(sources: [one, two], dest: dest, move: true, resolve: answers.resolve, control: OperationControl(), counter: ProgressCounter())
        #expect(r.errors.isEmpty && r.replaced.isEmpty)
        #expect(["x/a.txt", "x/old.txt", "x (2)/a.txt"].map { text(dest.appendingPathComponent($0)) } == ["1", "old", "2"])
    }

    /// Undo of a merge with a replaced file puts everything back, and redo does it all again; for a copy and a move.
    @MainActor @Test(arguments: [false, true]) func undoOfMergeBringsBackTheOldFile(_ move: Bool) async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = root.appendingPathComponent("drive")
        try await Task.detached { _ = try attachDrive() }.value
        defer { detach(mount) }
        let a = mount.appendingPathComponent("A/x"), b = mount.appendingPathComponent("B/x")
        for (f, body) in [("A/x/both.txt", "new"), ("A/x/sub/new.txt", "new"), ("B/x/both.txt", "old"), ("B/x/sub/old.txt", "old")] {
            try write(body, mount.appendingPathComponent(f))
        }
        chmod(a.path, 0o700)
        func state() -> [String: String] {
            var out: [String: String] = [:]
            for d in ["A", "B"] {
                for p in (try? fm.subpathsOfDirectory(atPath: mount.path + "/" + d)) ?? [] { out[d + "/" + p] = text(mount.appendingPathComponent(d + "/" + p)) ?? "" }
            }
            return out
        }
        let before = state()

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(b))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)
        model.activeTab.transfer([a], to: b.deletingLastPathComponent(), move: move, resolve: Answers { $0.canMerge ? .merge : .replace }.resolve)
        try await waitFor("the merge") { um.canUndo }
        let after = state()
        #expect(after["B/x/both.txt"] == "new" && after["B/x/sub/new.txt"] == "new" && after["B/x/sub/old.txt"] == "old")
        #expect((after["A/x"] == nil) == move)
        // The first undo is by the button that pops up.
        try await waitFor("the Undo button") { model.toast?.canUndo == true }
        #expect(model.toast?.message == (move ? "Moved" : "Copied") + " “x” to “B”")
        for i in 0..<2 {
            if i == 0 { model.undo() } else { um.undo() }
            try await waitFor("the undo") { state() == before }
            #expect(model.toast == nil)
            var st = stat()
            #expect(stat(a.path, &st) == 0 && st.st_mode & 0o777 == 0o700)
            um.redo()
            try await waitFor("the redo") { state() == after }
        }
        #expect(model.errorMessage == nil)
    }

    // MARK: Restore. On a disk image, whose Trash goes with it.

    /// Items from several folders, one gone since, go back under their old names in one step that Undo and Redo repeat.
    /// Right after they were trashed too, when macOS hasn't noted yet where they were.
    @MainActor @Test(arguments: ["APFS", "ExFAT"]) func restorePutsItemsBack(_ format: String) async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = root.appendingPathComponent("drive")
        try await Task.detached { _ = try attachDrive(format: format) }.value
        defer { detach(mount) }
        // Two with one name, so one gets another in the Trash. "é:/" has what Finder shows as a slash.
        let files = ["a/gone/one.txt", "a/one.txt", "é:x/ü:.txt", "top.txt"]
        for f in files { try write(f, mount.appendingPathComponent(f)) }
        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(mount))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager), tab = model.activeTab
        await tab.trash(files.map { mount.appendingPathComponent($0) })?.value
        try fm.removeItem(at: mount.appendingPathComponent("a/gone"))
        let trashed = Loader.trashed(on: [mount]).filter { !$0.isHidden }.map(\.url)
        #expect(trashed.count == 4 && trashed.allSatisfy(Location.inTrash))

        func back() -> Bool { files.allSatisfy { text(mount.appendingPathComponent($0)) == $0 } }
        await tab.restore(trashed, resolve: Answers { _ in .stop }.resolve).value
        try await waitFor("the restore") { back() && um.undoActionName == "Restore" }
        um.undo()
        try await waitFor("the undo") { trashed.allSatisfy { fm.fileExists(atPath: $0.path) } }
        #expect(!files.contains { fm.fileExists(atPath: mount.appendingPathComponent($0).path) })
        try await waitFor("Redo") { um.canRedo }
        um.redo()
        try await waitFor("the redo") { back() }
        #expect(model.errorMessage == nil)
    }

    /// A name that is taken again brings up the usual question. An item macOS has no note about stays, and the user is told.
    @MainActor @Test func restoreAsksAboutTakenNamesAndKeepsUnknownItems() async throws {
        defer { try? fm.removeItem(at: root) }
        let mount = root.appendingPathComponent("drive")
        try await Task.detached { _ = try attachDrive() }.value
        defer { detach(mount) }
        let f = mount.appendingPathComponent("a/x.txt"), trash = mount.appendingPathComponent(Location.trashOnDrive)
        try write("old", f)
        _ = NSApplication.shared
        let model = WindowModel(location: .folder(mount))
        defer { model.teardown() }
        await model.activeTab.trash([f])?.value
        try write("new", f)
        let stray = trash.appendingPathComponent("stray.txt")
        try write("stray", stray)
        let answers = Answers { _ in .keepBoth }
        await model.activeTab.restore([trash.appendingPathComponent("x.txt"), stray], resolve: answers.resolve).value
        try await waitFor("the restore") { text(mount.appendingPathComponent("a/x (2).txt")) == "old" }
        #expect(text(f) == "new" && answers.asked.map(\.existing.lastPathComponent) == ["x.txt"])
        #expect(text(stray) == "stray" && model.errorMessage?.contains("stray.txt") == true)
    }

    /// The notes on a drive from someone else can't lead out of it, and a damaged file is no notes at all.
    @Test func trashNotesAreNotTrusted() throws {
        defer { try? fm.removeItem(at: root) }
        let mount = try attachDrive()
        defer { detach(mount) }
        let dir = mount.appendingPathComponent("abcd"), f = dir.appendingPathComponent("x.txt")
        try write("x", f)
        try fm.trashItem(at: f, resultingItemURL: nil)
        let trash = mount.appendingPathComponent(Location.trashOnDrive), store = trash.appendingPathComponent(".DS_Store")
        for _ in 0..<250 where TrashPlaces.read(trash, settled: true).isEmpty { usleep(20_000) }
        #expect(TrashPlaces.read(trash, settled: true)["x.txt"]?.path.hasSuffix("/drive/abcd/x.txt") == true)
        let good = try Data(contentsOf: store)

        try fm.removeItem(at: dir)
        try fm.createSymbolicLink(at: dir, withDestinationURL: dest)   // now on the Mac's own disk
        #expect(TrashPlaces.read(trash, settled: true).isEmpty)
        try fm.removeItem(at: dir)
        func utf16(_ s: String) -> Data { s.data(using: .utf16BigEndian)! }
        var bad = good
        while let r = bad.range(of: utf16("abcd")) { bad.replaceSubrange(r, with: utf16("../.")) }
        try bad.write(to: store)
        #expect(TrashPlaces.read(trash, settled: true).isEmpty)
        for n in stride(from: 0, to: good.count, by: 97) {   // cut short, or a wrong number somewhere
            try good.prefix(n).write(to: store)
            _ = TrashPlaces.read(trash, settled: true)
            var broken = good
            broken[n] = 0xff
            try broken.write(to: store)
            _ = TrashPlaces.read(trash, settled: true)
        }
    }

    /// The home folder's Trash, where macOS notes places from the top of the disk. Only on GitHub: elsewhere it is yours.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] != nil)) func notesInTheHomeTrash() throws {
        defer { try? fm.removeItem(at: root) }
        let f = src.appendingPathComponent("home-\(UUID().uuidString).txt")
        try write("x", f)
        var out: NSURL?
        try fm.trashItem(at: f, resultingItemURL: &out)
        let there = try #require(out as URL?)
        defer { try? fm.removeItem(at: there) }
        for _ in 0..<250 where TrashPlaces.read(Location.trashURL, settled: true)[there.lastPathComponent] == nil { usleep(20_000) }
        let place = try #require(TrashPlaces.read(Location.trashURL, settled: true)[there.lastPathComponent])
        #expect(["", "/private"].contains { $0 + f.path == place.path })
    }

    @Test func ancestorNeedsWholeFolderName() {
        #expect(FileNaming.isAncestor("/a/b", of: "/a/b/c"))
        #expect(!FileNaming.isAncestor("/a/b", of: "/a/bc"))
    }
}
