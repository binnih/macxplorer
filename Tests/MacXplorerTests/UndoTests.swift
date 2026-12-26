import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MacXplorer

@MainActor func waitFor(_ what: String, _ done: () -> Bool) async throws {
    for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) }
    try #require(done(), "timed out waiting for \(what)")
}

/// Moves as the app runs them: through a window's tabs, its undo manager and the transfer engine.
@MainActor @Suite(.serialized) struct UndoTests {
    let fm = FileManager.default

    /// Move a.txt from A to B, put a new a.txt in A, undo (the moved file comes back as "a (2).txt"), redo:
    /// the redo must move "a (2).txt" again, to its name from before, never the new a.txt.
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
        try await waitFor("the redo") { !ops.hasActiveTransfers && text(b.appendingPathComponent("a.txt")) != nil }
        #expect(text(b.appendingPathComponent("a.txt")) == "moved")
        #expect(text(a.appendingPathComponent("a (2).txt")) == nil)
        #expect(text(a.appendingPathComponent("a.txt")) == "new")
    }

    /// A moved file that became "report (2).pdf" because the name was taken gets its own name back on undo, and
    /// "report (2).pdf" again on redo. The file that had the name stays as it is.
    @Test func undoOfMoveBringsBackTheName() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        for d in [a, b] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("mine".utf8).write(to: a.appendingPathComponent("report.pdf"))
        try Data("other".utf8).write(to: b.appendingPathComponent("report.pdf"))
        func text(_ u: URL) -> String? { try? String(contentsOf: u, encoding: .utf8) }

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(a))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager), ops = Operations.shared

        model.activeTab.transfer([a.appendingPathComponent("report.pdf")], to: b, move: true, resolve: { _ in (.keepBoth, false) })
        try await waitFor("the move") { um.canUndo }
        #expect(text(b.appendingPathComponent("report (2).pdf")) == "mine")
        um.undo()
        try await waitFor("the undo") { !ops.hasActiveTransfers && text(b.appendingPathComponent("report (2).pdf")) == nil }
        #expect(try fm.contentsOfDirectory(atPath: a.path) == ["report.pdf"])
        um.redo()
        try await waitFor("the redo") { !ops.hasActiveTransfers && text(a.appendingPathComponent("report.pdf")) == nil }
        #expect(text(b.appendingPathComponent("report (2).pdf")) == "mine")
        #expect(text(b.appendingPathComponent("report.pdf")) == "other")
    }

    /// Starts a move in a new tab and returns that tab's id, keeping no reference to the tab itself.
    private func moveInNewTab(_ model: WindowModel, _ item: URL, to dest: URL) -> UUID {
        model.newTab()
        model.activeTab.transfer([item], to: dest, move: true)
        return model.activeTab.id
    }

    /// Closing the tab that started a move must not stop bookmarks from following the moved folder.
    @Test func bookmarksFollowMoveAfterTabCloses() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let proj = root.appendingPathComponent("A/proj"), b = root.appendingPathComponent("B")
        try fm.createDirectory(at: proj, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(root))
        model.attach(window)
        defer { model.teardown() }
        let lib = Library.shared, saved = lib.bookmarks
        defer { lib.bookmarks = saved }
        lib.bookmarks = [proj.path]

        model.closeTab(moveInNewTab(model, proj, to: b))
        try await waitFor("the move") { !Operations.shared.hasActiveTransfers && lib.bookmarks != [proj.path] }
        #expect(lib.bookmarks == [b.appendingPathComponent("proj").path])
    }

    /// Renaming through the question: its field has the name each time (it was empty when the name was the same as last
    /// time), and what is typed there is used, after the question about a changed extension.
    @Test func renameQuestions() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let a = root.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: a)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let model = WindowModel(location: .folder(root))
        window.contentView = NSHostingView(rootView: Color.clear.modifier(DialogsModifier(model: model)))
        model.attach(window)
        window.orderFrontRegardless()
        defer { model.teardown(); window.close() }
        func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
        func shown<V: NSView>(_: V.Type) -> [V] { (window.attachedSheet?.contentView.map(views) ?? []).compactMap { $0 as? V } }
        func field() -> NSTextField? { shown(NSTextField.self).first(where: \.isEditable) }
        func press(_ title: String) async throws {
            try await waitFor(title) { shown(NSButton.self).contains { $0.title == title } }
            shown(NSButton.self).first { $0.title == title }?.performClick(nil)
        }
        for _ in 1...2 {
            model.promptRename(a)
            #expect(field()?.stringValue == "a.txt")
            try await press("Cancel")
            try await waitFor("the end of the question") { window.attachedSheet == nil }
        }
        model.promptRename(a)
        field()?.stringValue = "b.md"
        try await press("Rename")
        try await press("Keep .txt")
        try await waitFor("the rename") { fm.fileExists(atPath: root.path + "/b.txt") }
    }

    /// Undo and redo of a rename run off the main thread, yet the redo must still be filed as the redo; the folder's
    /// own sort follows it each time.
    @Test func renameUndoRedoCarriesFolderSort() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(root))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)
        let lib = Library.shared
        lib.rememberSort(.size, ascending: false, for: a.path)

        await model.activeTab.rename(a, to: "B")?.value
        #expect(fm.fileExists(atPath: b.path) && lib.hasOwnSort(for: b.path) && !lib.hasOwnSort(for: a.path))
        um.undo()
        try await waitFor("the undo") { fm.fileExists(atPath: a.path) && !Operations.shared.hasActiveTransfers }
        try await waitFor("the sort") { lib.hasOwnSort(for: a.path) }
        #expect(um.canRedo)
        um.redo()
        try await waitFor("the redo") { fm.fileExists(atPath: b.path) && lib.hasOwnSort(for: b.path) }
        #expect(lib.sort(for: b.path) == (.size, false))
    }

    /// Renames in a new tab and closes it, keeping no reference to the tab itself.
    private func renameInClosedTab(_ model: WindowModel, _ item: URL, to name: String) {
        model.newTab()
        model.activeTab.rename(item, to: name)
        model.closeActiveTab()
    }

    /// Undo after the tab that did the work is closed: it must still work (it used to crash the app).
    @Test func undoWorksAfterItsTabCloses() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let a = root.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: a)

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(root))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)

        renameInClosedTab(model, a, to: "b.txt")
        #expect(model.tabs.count == 1)
        try await waitFor("the rename") { um.canUndo }   // it finishes in the background, after the tab closed
        try await Task.sleep(for: .milliseconds(500))   // lets the closed tab's last work let go of it
        um.undo()
        try await waitFor("the undo") { fm.fileExists(atPath: a.path) }
    }

    /// Redo pressed while the undo of a move is still moving things back waits for it, then moves them again.
    @Test func redoWhileMoveUndoRunsWaitsForIt() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: a.appendingPathComponent("x.txt"))

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(a))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)

        model.activeTab.transfer([a.appendingPathComponent("x.txt")], to: b, move: true)
        try await waitFor("the move") { um.canUndo }
        um.undo()
        um.redo()   // the move back hasn't even started
        // The redo's own move to B, found by being new: finished moves drop out of the list after 10 s.
        let before = Set(Operations.shared.transfers.map(\.id))
        try await waitFor("the redo") {
            Operations.shared.transfers.contains { $0.destination.path == b.path && !before.contains($0.id) && !$0.isActive }
        }
        #expect(fm.fileExists(atPath: b.appendingPathComponent("x.txt").path))
        #expect(!fm.fileExists(atPath: a.appendingPathComponent("x.txt").path))
    }

    /// A Move to Trash that moved nothing (the file was already gone) leaves no Undo step that would do nothing.
    @Test func trashThatMovedNothingLeavesNoUndo() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(root))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)

        model.activeTab.trash([root.appendingPathComponent("gone.txt")])
        try await waitFor("the error") { model.errorMessage != nil }
        #expect(!um.canUndo)
    }

    /// Undo of a copy leaves alone a different file that has taken the copy's name since.
    /// (Only that case is run: the other one would put a test file in your real Trash.)
    @Test func undoCopySparesFileThatTookItsName() async throws {
        let root = fm.temporaryDirectory.appendingPathComponent("macxplorer-undo-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: a.appendingPathComponent("photo.jpg"))
        let copy = b.appendingPathComponent("photo.jpg")

        _ = NSApplication.shared
        let window = NSWindow()
        let model = WindowModel(location: .folder(b))
        model.attach(window)
        defer { model.teardown() }
        let um = try #require(window.undoManager)

        model.activeTab.transfer([a.appendingPathComponent("photo.jpg")], to: b, move: false)
        try await waitFor("the copy") { um.canUndo }
        try fm.removeItem(at: copy)
        try Data("someone else's".utf8).write(to: copy)
        um.undo()
        #expect(try String(contentsOf: copy, encoding: .utf8) == "someone else's")
    }
}

