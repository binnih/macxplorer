import Foundation
import AppKit
import Observation

struct PropertiesRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct Toast: Identifiable, Equatable {
    let id = UUID()
    let message: String
    let canUndo: Bool
}

/// A rename that waits for an answer, because it changes the file's extension from `old` to `new` (empty: none).
struct ExtensionChange {
    let url: URL, name: String, old: String, new: String
    /// The new name with the old extension.
    var kept: String { (new.isEmpty ? name : String(name.dropLast(new.count + 1))) + "." + old }
}

/// One window: its tabs, dialogs and keyboard handling.
@MainActor @Observable
final class WindowModel {
    var tabs: [TabModel] = []
    var activeTabID: UUID

    // Dialog state
    var extensionChange: ExtensionChange?
    var deletePrompt = false
    var deleteURLs: [URL] = []
    var deleteNoTrash = false   // asked instead of Move to Trash, on a drive that has none
    var emptyTrashPrompt = false
    var errorMessage: String?
    var properties: PropertiesRequest?
    var showShortcuts = false
    var toast: Toast?
    var showOperations = false
    var detailWidth: CGFloat = 800

    // Focus requests for the header bar
    var searchFocusToken = 0
    var locationFocusToken = 0

    @ObservationIgnored weak var nsWindow: NSWindow?
    @ObservationIgnored var openWindowHandler: ((URL) -> Void)?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var started = false

    var undoManager: UndoManager? { nsWindow?.undoManager }

    init(location: Location) {
        let tab = TabModel(location: location, window: nil)
        tabs = [tab]
        activeTabID = tab.id
        tab.window = self
    }

    var activeTab: TabModel { tabs.first { $0.id == activeTabID } ?? tabs[0] }

    func start() {
        guard !started else { return }
        started = true
        activeTab.start()
        runDemoCopyIfRequested()
    }

    /// Testing aid (debug builds only): MACXPLORER_DEMO_COPY="<dest>|<source>|<source>…" starts a copy at launch
    /// so the progress UI can be checked.
    private static var demoCopyDone = false
    private func runDemoCopyIfRequested() {
        #if DEBUG
        guard !Self.demoCopyDone, let spec = ProcessInfo.processInfo.environment["MACXPLORER_DEMO_COPY"] else { return }
        Self.demoCopyDone = true
        let parts = spec.split(separator: "|").map { URL(fileURLWithPath: String($0)) }
        guard parts.count >= 2 else { return }
        activeTab.go(to: .folder(parts[0]))
        activeTab.transfer(Array(parts.dropFirst()), to: parts[0], move: false)
        #endif
    }

    func attach(_ w: NSWindow) {
        guard nsWindow !== w else { return }
        nsWindow = w
        w.tabbingMode = .disallowed
        installKeyMonitor()
    }

    func teardown() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        tabs.forEach { $0.close() }
    }

    // MARK: Tabs

    func newTab(_ loc: Location? = nil, activate: Bool = true) {
        let tab = TabModel(location: loc ?? activeTab.location, window: self)
        if let i = tabs.firstIndex(where: { $0.id == activeTabID }) { tabs.insert(tab, at: i + 1) } else { tabs.append(tab) }
        tab.start()
        if activate { activeTabID = tab.id }
    }

    func closeTab(_ id: UUID) {
        guard tabs.count > 1 else { nsWindow?.performClose(nil); return }
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[i].close()
        tabs.remove(at: i)
        if activeTabID == id { activeTabID = tabs[min(i, tabs.count - 1)].id }
    }

    func closeActiveTab() { closeTab(activeTabID) }

    func selectTab(index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeTabID = tabs[index].id
    }

    func selectNextTab() {
        guard let i = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        activeTabID = tabs[(i + 1) % tabs.count].id
    }

    func selectPreviousTab() {
        guard let i = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        activeTabID = tabs[(i - 1 + tabs.count) % tabs.count].id
    }

    func reloadAllTabs() { tabs.forEach { $0.reload() } }

    // MARK: Dialogs

    func promptNewFolder() {
        guard activeTab.location.folderURL != nil else { return }
        askName("New Folder", name: "Untitled Folder", button: "Create") { $0.createFolder(named: $1) }
    }

    func promptNewFile(template: URL? = nil) {
        guard activeTab.location.folderURL != nil else { return }
        askName("New Document", name: template?.lastPathComponent ?? "Untitled Document", button: "Create") { $0.createFile(named: $1, template: template) }
    }

    func promptRename(_ url: URL? = nil) {
        let tab = activeTab
        guard let url = url ?? (tab.selection.count == 1 ? tab.selection.first : nil) else { return }
        askName("Rename", about: "Rename “\(url.lastPathComponent)”", name: url.lastPathComponent, button: "Rename") { $0.rename(url, to: $1) }
    }

    /// Not a SwiftUI alert: its name field is empty if it opens with the same text as last time.
    private func askName(_ title: String, about: String = "", name: String, button: String, then act: @escaping @MainActor (TabModel, String) -> Void) {
        guard let nsWindow, nsWindow.attachedSheet == nil else { return }
        let a = NSAlert(), field = NSTextField(string: name)
        a.messageText = title
        a.informativeText = about
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Cancel")
        field.frame.size.width = 230
        field.usesSingleLineMode = true
        field.setAccessibilityLabel("Name")
        a.accessoryView = field
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: nsWindow) { [weak self] answer in
            if let self, answer == .alertFirstButtonReturn { act(self.activeTab, field.stringValue) }
        }
    }

    func confirmDeletePermanently(_ urls: [URL]? = nil, noTrash: Bool = false) {
        let list = urls ?? activeTab.selectedItems.map(\.url)
        guard !list.isEmpty else { return }
        deleteURLs = list
        deleteNoTrash = noTrash
        deletePrompt = true
    }

    func showProperties(_ urls: [URL]? = nil) {
        let tab = activeTab
        let list = urls ?? (tab.selection.isEmpty ? tab.location.folderURL.map { [$0] } ?? [] : tab.selectedItems.map(\.url))
        guard !list.isEmpty else { return }
        properties = PropertiesRequest(urls: list)
    }

    /// Only the first lines: an alert doesn't scroll, so one line for each of 60 files would push OK off the screen.
    func showError(_ message: String) {
        let lines = message.split(separator: "\n")
        errorMessage = lines.count <= 10 ? message : lines.prefix(10).joined(separator: "\n") + "\n…and \(lines.count - 10) more."
    }

    /// Pops the progress panel open if a copy is still going after a moment (quick copies stay quiet).
    func operationStarted(_ op: FileOperation) {
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            if op.isActive { self?.showOperations = true }
        }
    }

    func showToast(_ message: String, undo: Bool) {
        let t = Toast(message: message, canUndo: undo)
        toast = t
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(undo ? 6 : 3))
            if self?.toast?.id == t.id { self?.toast = nil }
        }
    }

    func undo() {
        undoManager?.undo()
        toast = nil
    }

    /// Counts undo and redo steps as they are added.
    @ObservationIgnored private(set) var undoSteps = 0

    /// A new undo or redo step: a toast's Undo button would now undo that step, not the one the toast is about.
    func undoRegistered() {
        undoSteps += 1
        if toast?.canUndo == true { toast = nil }
    }

    // MARK: Header bar

    func beginLocationEdit() {
        activeTab.beginLocationEdit()
        locationFocusToken += 1
    }

    func toggleSearch() {
        let tab = activeTab
        if tab.searchActive { tab.endSearch() } else { tab.beginSearch(); searchFocusToken += 1 }
    }

    func beginTypeAheadSearch(_ text: String) {
        let tab = activeTab
        if tab.searchActive { tab.searchText += text } else { tab.beginSearch(with: text) }
        searchFocusToken += 1
    }

    func zoom(_ delta: Int) {
        let lib = Library.shared
        if activeTab.viewMode == .grid {
            lib.gridZoom = delta == 0 ? 1 : min(max(lib.gridZoom + delta, 0), Library.gridSizes.count - 1)
        } else {
            lib.listZoom = delta == 0 ? 0 : min(max(lib.listZoom + delta, 0), Library.listSizes.count - 1)
        }
    }

    func clearFirstResponder() {
        guard let w = nsWindow else { return }
        if !(w.firstResponder is NSWindow) { w.makeFirstResponder(nil) }
    }

    func moveCaretToEnd() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated {
                if let tv = self?.nsWindow?.firstResponder as? NSTextView { tv.moveToEndOfDocument(nil) }
            }
        }
    }

    // MARK: Keyboard (GNOME Files shortcuts that menus can't express)

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let handled = MainActor.assumeIsolated { self.handleKey(event) }
            return handled ? nil : event
        }
    }

    private func handleKey(_ e: NSEvent) -> Bool {
        guard let win = nsWindow, e.window === win, win.attachedSheet == nil, win.isKeyWindow else { return false }
        let tab = activeTab
        let flags = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = e.keyCode
        let editing = win.firstResponder is NSText

        // Tab switching works everywhere: Ctrl+Tab / Ctrl+Shift+Tab, Ctrl+PgUp/PgDn. Option+1…9 only outside text
        // fields: on many keyboards it types @, [ or ].
        if code == 48 && flags.contains(.control) {
            flags.contains(.shift) ? selectPreviousTab() : selectNextTab()
            return true
        }
        if flags == [.control] && (code == 116 || code == 121) {
            code == 116 ? selectPreviousTab() : selectNextTab()
            return true
        }
        if !editing, flags == [.option], let ch = e.charactersIgnoringModifiers, let n = Int(ch), (1...9).contains(n) {
            selectTab(index: n - 1)
            return true
        }
        // While the location entry is showing, Return/Escape belong to it even if focus slipped away.
        if tab.editingLocation && flags.isEmpty && (code == 36 || code == 76 || code == 53) {
            if code == 53 { tab.editingLocation = false } else { tab.commitLocation() }
            return true
        }
        if editing {
            // Down arrow from the search field jumps into the results.
            if code == 125 && flags.isEmpty && tab.searchActive && !tab.displayedItems.isEmpty && !tab.editingLocation {
                win.makeFirstResponder(nil)
                tab.moveCursor(to: 0, extend: false)
                return true
            }
            return false
        }

        switch (code, flags) {
        case (123, [.option]): tab.goBack(); return true
        case (124, [.option]): tab.goForward(); return true
        case (126, [.option]): tab.goUp(); return true
        case (125, [.option]): tab.openSelection(); return true
        case (115, [.option]): tab.goHome(); return true
        case (4, [.control]): Library.shared.showHidden.toggle(); return true
        case (37, [.control]): beginLocationEdit(); return true
        case (120, []): promptRename(); return true                        // F2
        case (117, []): tab.trashSelection(); return true                  // Delete
        case (117, [.shift]): confirmDeletePermanently(); return true      // Shift+Delete
        case (51, []): tab.goBack(); return true                           // Backspace
        case (53, []):                                                     // Escape
            if tab.searchActive { tab.endSearch() } else { tab.selection = [] }
            return true
        case (36, []), (76, []): tab.openSelection(); return true          // Return / Enter
        case (49, []): QuickLook.shared.toggle(self); return true  // Space
        default: break
        }

        // The list view's table handles its own keys.
        if !(win.firstResponder is NSTableView) && moveInGrid(code, flags) { return true }

        // Type-ahead: just start typing to search, like GNOME Files.
        if flags.subtracting(.shift).isEmpty, tab.canSearch, let chars = e.characters, !chars.isEmpty,
           let s = chars.unicodeScalars.first, s.value >= 32, s.value != 127, s.value < 0xF700 {
            beginTypeAheadSearch(chars)
            return true
        }
        return false
    }

    /// Grid keyboard navigation.
    private func moveInGrid(_ code: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
        let tab = activeTab
        guard tab.viewMode == .grid, flags.subtracting(.shift).isEmpty else { return false }
        let ext = flags.contains(.shift)
        let cols = max(tab.gridColumns, 1)
        switch code {
        case 123: tab.moveCursor(-1, extend: ext)
        case 124: tab.moveCursor(1, extend: ext)
        case 125: tab.moveCursor(cols, extend: ext)
        case 126: tab.moveCursor(-cols, extend: ext)
        case 115: tab.moveCursor(to: 0, extend: ext)
        case 119: tab.moveCursor(to: tab.displayedItems.count - 1, extend: ext)
        default: return false
        }
        return true
    }

    /// An arrow key pressed in the Quick Look preview.
    func moveSelection(_ e: NSEvent) -> Bool {
        guard (123...126).contains(e.keyCode), let win = nsWindow, win.attachedSheet == nil else { return false }
        if let table = win.firstResponder as? NSTableView {
            guard e.keyCode >= 125 else { return false }   // up and down
            table.keyDown(with: e)
            return true
        }
        return moveInGrid(e.keyCode, e.modifierFlags.intersection([.command, .option, .control, .shift]))
    }
}
