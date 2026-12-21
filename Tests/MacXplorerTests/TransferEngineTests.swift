import AppKit
import Foundation
import Testing
@testable import MacXplorer

/// The copy engine writes and deletes user files, so its main paths are checked on a real temp folder.
@Suite struct TransferEngineTests {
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

    /// A small disk image stands in for another drive. Detach it with `detach`.
    private func attachDrive(format: String = "APFS") throws -> URL {
        let image = root.appendingPathComponent("drive.dmg")
        let mount = root.appendingPathComponent("drive")
        let made = Shell.run("/usr/bin/hdiutil", ["create", "-size", "20m", "-fs", format, "-volname", "MXTEST", image.path])
        try #require(made.status == 0, "hdiutil create: \(made.output)")
        let attached = Shell.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse"])
        try #require(attached.status == 0, "hdiutil attach: \(attached.output)")
        #expect(!Loader.sameVolume(src, mount))
        return mount
    }

    private func detach(_ mount: URL) { _ = Shell.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }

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
        let saved = try #require(try fm.contentsOfDirectory(atPath: out.path).first { $0.hasSuffix(".bin") })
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

    /// When a planned name is taken before the item is copied, that item must fail without deleting or merging
    /// into what took it. On a case-insensitive disk "A.txt" is free while planning but taken once "a.txt" is
    /// copied, which makes that race repeatable.
    @Test func failedItemLeavesOthersAlone() throws {
        defer { try? fm.removeItem(at: root) }
        guard FileNaming.occupied(src.appendingPathComponent("SUB").path) else { return }   // case-sensitive disk
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other.appendingPathComponent("SRC"), withIntermediateDirectories: true)
        try Data("other".utf8).write(to: other.appendingPathComponent("A.txt"))
        try Data("b".utf8).write(to: other.appendingPathComponent("SRC/b.txt"))

        let files = run([src.appendingPathComponent("sub/a.txt"), other.appendingPathComponent("A.txt")], to: dest)
        #expect(files.errors.count == 1)
        #expect(try String(contentsOf: dest.appendingPathComponent("a.txt"), encoding: .utf8) == "hello")

        let folders = run([src, other.appendingPathComponent("SRC")], to: dest)
        #expect(folders.errors.count == 1)
        #expect(fm.fileExists(atPath: dest.appendingPathComponent("src/sub/a.txt").path))
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent("src/b.txt").path))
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
        tab.createFolder(named: "note.txt")
        try await waitFor("the name-in-use error") { model.errorMessage != nil }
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
    /// of ~/Library and hidden items stay out.
    @Test func recentKeepsCloudFilesNewestFirst() {
        let tag = "   kMDItemLastUsedDate = "
        let output = [
            "/Users/u/Documents/old note.txt\(tag)2026-01-02 10:00:00 +0000",
            "/Users/u/Library/CloudStorage/OneDrive/plan.docx\(tag)2026-03-01 09:00:00 +0000",
            "/Users/u/Library/Mobile Documents/com~apple~CloudDocs/list.txt\(tag)2026-02-01 09:00:00 +0000",
            "/Users/u/Library/Caches/x.db\(tag)2026-04-01 09:00:00 +0000",
            "/Users/u/.config/y\(tag)2026-04-01 09:00:00 +0000",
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

    @Test func ancestorNeedsWholeFolderName() {
        #expect(FileNaming.isAncestor("/a/b", of: "/a/b/c"))
        #expect(!FileNaming.isAncestor("/a/b", of: "/a/bc"))
    }
}
