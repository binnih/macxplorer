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

    /// A move to another drive copies the data in chunks, then deletes the original: the path that can lose data.
    /// A small disk image stands in for the other drive.
    @Test func moveBetweenDrivesCopiesThenRemovesSource() throws {
        defer { try? fm.removeItem(at: root) }
        let image = root.appendingPathComponent("drive.dmg")
        let mount = root.appendingPathComponent("drive")
        let made = Shell.run("/usr/bin/hdiutil", ["create", "-size", "20m", "-fs", "APFS", "-volname", "MXTest", image.path])
        try #require(made.status == 0, "hdiutil create: \(made.output)")
        let attached = Shell.run("/usr/bin/hdiutil", ["attach", image.path, "-mountpoint", mount.path, "-nobrowse"])
        try #require(attached.status == 0, "hdiutil attach: \(attached.output)")
        defer { _ = Shell.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        #expect(!Loader.sameVolume(src, mount))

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

    @Test func ancestorNeedsWholeFolderName() {
        #expect(FileNaming.isAncestor("/a/b", of: "/a/b/c"))
        #expect(!FileNaming.isAncestor("/a/b", of: "/a/bc"))
    }
}
