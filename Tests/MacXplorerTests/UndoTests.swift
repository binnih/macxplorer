import AppKit
import Foundation
import Testing
@testable import MacXplorer

/// Undo and redo of a move run through a window's undo manager and the transfer engine, as in the app.
@MainActor @Suite struct UndoTests {
    let fm = FileManager.default

    private func waitFor(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), "timed out waiting for \(what)")
    }

    /// Move a.txt from A to B, put a new a.txt in A, undo (the moved file comes back as "a (2).txt"), redo:
    /// the redo must move "a (2).txt" again, never the new a.txt.
    @Test func redoMovesWhatUndoMovedBack() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("moved".utf8).write(to: a.appendingPathComponent("a.txt"))
        func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(a))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)
        let ops = Operations.shared

        model.activeTab.transfer([a.appendingPathComponent("a.txt")], to: b, move: true)
        try await waitFor("the move") { um.canUndo }

        try Data("new".utf8).write(to: a.appendingPathComponent("a.txt"))
        um.undo()
        try await waitFor("the undo") { !ops.hasActiveTransfers && text(a.appendingPathComponent("a (2).txt")) != nil }
        #expect(text(a.appendingPathComponent("a (2).txt")) == "moved")

        um.redo()
        try await waitFor("the redo") { !ops.hasActiveTransfers && text(b.appendingPathComponent("a (2).txt")) != nil }
        #expect(text(b.appendingPathComponent("a (2).txt")) == "moved")   // the engine keeps the name it came back with
        #expect(text(a.appendingPathComponent("a.txt")) == "new")
    }
}
