import Foundation

/// Where the items in a Trash came from. macOS notes that in the Trash's .DS_Store file, for Finder's Put Back, whichever
/// app moved them there. Not for files put there another way, such as with `mv`. There is no API for it, and the
/// file's format isn't documented by Apple.
enum TrashPlaces {
    /// The original place of each item in `trash` that has one noted, by its name in the Trash. macOS writes the notes up to
    /// two seconds late: unless `settled`, items newer than the file are left out, as a note there can be about an earlier
    /// item with the same name.
    static func read(_ trash: URL, settled: Bool) -> [String: URL] {
        let file = trash.appendingPathComponent(".DS_Store")
        let written = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let data = try? Data(contentsOf: file),
              let drive = try? trash.resourceValues(forKeys: [.volumeURLKey]).volume,
              let notes = try? notes(in: [UInt8](data)) else { return [:] }
        var out: [String: URL] = [:]
        for (item, note) in notes {
            guard let folder = note["ptbL"], let name = note["ptbN"] else { continue }
            let parts = folder.split(separator: "/").map(String.init) + [name]
            if !settled, let written, let added = (try? trash.appendingPathComponent(item).resourceValues(forKeys: [.addedToDirectoryDateKey]))?
                .addedToDirectoryDate, added > written { continue }
            // Whoever wrote to a USB drive wrote its notes too: they mustn't lead anywhere else.
            guard !name.isEmpty, !name.contains("/"), !parts.contains(".."), !parts.contains(".") else { continue }
            let place = parts.reduce(drive) { $0.appendingPathComponent($1, isDirectory: false) }
            var there = place.deletingLastPathComponent()
            while !isFolder(there) && there.path != "/" { there = there.deletingLastPathComponent() }
            if Loader.sameVolume(there.resolvingSymlinksInPath(), trash) { out[item] = place }
        }
        return out
    }

    static func isFolder(_ u: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) && isDir.boolValue
    }

    private struct Damaged: Error {}

    private struct Reader {
        let bytes: [UInt8]
        var at: Int

        mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
            guard n >= 0, at >= 0, n <= bytes.count - at else { throw Damaged() }
            defer { at += n }
            return bytes[at..<at + n]
        }
        mutating func int() throws -> Int { try take(4).reduce(0) { $0 << 8 | Int($1) } }
        mutating func code() throws -> String { String(decoding: try take(4), as: UTF8.self) }
        mutating func text() throws -> String {
            let b = Array(try take(try int() * 2))
            return String(decoding: stride(from: 0, to: b.count, by: 2).map { UInt16(b[$0]) << 8 | UInt16(b[$0 + 1]) }, as: UTF16.self)
        }
    }

    /// The text entries of each item. The file is a list of blocks, and the block named DSDB leads to a B-tree of entries.
    /// Read as a tree, since blocks no longer in use still hold old entries.
    private static func notes(in bytes: [UInt8]) throws -> [String: [String: String]] {
        var head = Reader(bytes: bytes, at: 4)
        guard try head.code() == "Bud1" else { throw Damaged() }
        var info = Reader(bytes: bytes, at: try head.int() + 4)
        let count = try info.int()
        _ = try info.int()
        guard count <= bytes.count / 4 else { throw Damaged() }
        let blocks = try (0..<count).map { _ in try info.int() }
        _ = try info.take((256 - count % 256) % 256 * 4)   // the list is padded to a multiple of 256
        func block(_ i: Int) throws -> Reader {
            guard blocks.indices.contains(i) else { throw Damaged() }
            return Reader(bytes: bytes, at: blocks[i] & ~0x1f + 4)   // the low bits are its size
        }

        var root: Int?
        for _ in 0..<(try info.int()) {
            let name = String(decoding: try info.take(Int(try info.take(1).first!)), as: UTF8.self), i = try info.int()
            if name == "DSDB" { root = i }
        }
        guard let root else { throw Damaged() }
        var tree = try block(root)

        var out: [String: [String: String]] = [:], left = [try tree.int()], seen = Set<Int>()
        while let node = left.popLast() {
            guard seen.insert(node).inserted else { throw Damaged() }
            var r = try block(node)
            let last = try r.int()   // 0 in a node without others below it
            if last != 0 { left.append(last) }
            for _ in 0..<(try r.int()) {
                if last != 0 { left.append(try r.int()) }
                let item = try r.text(), key = try r.code()
                switch try r.code() {
                case "bool": _ = try r.take(1)
                case "long", "shor", "type": _ = try r.take(4)
                case "comp", "dutc": _ = try r.take(8)
                case "blob": _ = try r.take(try r.int())
                case "ustr": out[item, default: [:]][key] = try r.text()
                default: throw Damaged()
                }
            }
        }
        return out
    }
}
