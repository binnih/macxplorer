import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct WindowSeed: Codable, Hashable {
    var id = UUID()
    var path: String?
}

@main
struct MacXplorerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup(for: WindowSeed.self) { $seed in
            RootView(seed: seed)
        } defaultValue: {
            WindowSeed()
        }
        .defaultSize(width: 1100, height: 700)
        .windowToolbarStyle(.unified)
        .commands { MacXplorerCommands() }

        Settings { PreferencesView() }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.url(forResource: "AppIcon", withExtension: "icns") == nil {
            NSApp.applicationIconImage = NSWorkspace.shared.icon(for: .folder)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// At launch and each time the user comes back: a file manager can stay open for weeks. Asks at most once a day.
    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { Updates.checkDaily() }
    }

    /// Don't silently kill work in progress: ask, then stop cleanly (removing the half-copied item) before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let ops = MainActor.assumeIsolated { Operations.shared }
        // `running` counts moves to the Trash, which can't be stopped.
        let busy = MainActor.assumeIsolated { ops.hasActiveTransfers || ops.running > 0 }
        guard busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "MacXplorer is still working on files"
        alert.informativeText = "If you quit now, copying, compressing and extracting are stopped: items that already finished are kept, and the one in progress is removed. Deleting is stopped too, but what is already deleted can’t be brought back. Moving to the Trash may be left half done."
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        MainActor.assumeIsolated { ops.cancelAll() }
        Task { @MainActor in
            // No time limit: quitting mid-cleanup would leave a half-copied file under its full name. A copy stuck
            // on an unreachable share stops when the share's own timeout ends the blocked read.
            while ops.hasActiveTransfers { try? await Task.sleep(for: .milliseconds(100)) }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct RootView: View {
    @State private var model: WindowModel

    init(seed: WindowSeed) {
        let loc: Location = seed.path.map { .folder(URL(fileURLWithPath: $0, isDirectory: true)) } ?? .home
        _model = State(initialValue: WindowModel(location: loc))
    }

    var body: some View {
        BrowserWindowView(model: model)
            .focusedSceneValue(\.windowModel, model)
    }
}

// MARK: - Focused window plumbing for menu commands

struct WindowModelKey: FocusedValueKey { typealias Value = WindowModel }

extension FocusedValues {
    var windowModel: WindowModel? {
        get { self[WindowModelKey.self] }
        set { self[WindowModelKey.self] = newValue }
    }
}

/// When a text field is being edited, standard editing commands go to it instead of the file view.
@MainActor
enum TextEditing {
    static var isEditing: Bool { NSApp.keyWindow?.firstResponder is NSText }
    static func forward(_ sel: Selector) -> Bool {
        guard isEditing else { return false }
        NSApp.sendAction(sel, to: nil, from: nil)
        return true
    }
}

// MARK: - Menu bar

struct MacXplorerCommands: Commands {
    @FocusedValue(\.windowModel) private var window: WindowModel?

    private var tab: TabModel? { window?.activeTab }
    private var hasSelection: Bool { !(tab?.selection.isEmpty ?? true) }
    private var inFolder: Bool { tab?.location.folderURL != nil }

    var body: some Commands {
        SidebarCommands()

        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Updates.check(quiet: false) }
        }

        CommandGroup(after: .newItem) {
            Button("New Tab") { window?.newTab() }
                .keyboardShortcut("t")
                .disabled(window == nil)
            Divider()
            Button("New Folder…") { window?.promptNewFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!inFolder)
            Button("New Empty Document…") { window?.promptNewFile() }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(!inFolder)
            Divider()
            Button("Open") {
                if TextEditing.forward(#selector(NSResponder.moveToEndOfDocument(_:))) { return }
                tab?.openSelection()
            }
            .keyboardShortcut(.downArrow)
            .disabled(!hasSelection)
            Button("Open in New Tab") { if let t = tab { t.openInNewTabs(t.selectedItems) } }
                .keyboardShortcut(.return, modifiers: [.command])
                .disabled(!hasSelection)
            Button("Open in New Window") { if let t = tab { t.openInNewWindow(t.selectedItems) } }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(!hasSelection)
            Divider()
            Button("Rename…") { window?.promptRename() }
                .disabled(tab?.selection.count != 1)
            Button("Compress…") { if let t = tab { t.compress(t.selectedItems.map(\.url)) } }
                .disabled(!hasSelection)
            Divider()
            Button("Move to Trash") {
                if TextEditing.forward(#selector(NSResponder.deleteToBeginningOfLine(_:))) { return }
                tab?.trashSelection()
            }
            .keyboardShortcut(.delete)
            .disabled(!hasSelection)
            Button("Delete Permanently…") { window?.confirmDeletePermanently() }
                .keyboardShortcut(.delete, modifiers: [.command, .option])
                .disabled(!hasSelection)
            Button("Empty Trash…") { window?.emptyTrashPrompt = true }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(window == nil)
            Divider()
            Button("Star") { tab?.toggleStarSelection() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(!hasSelection)
            Button("Bookmark This Location") { tab?.bookmarkCurrent() }
                .keyboardShortcut("d")
                .disabled(!inFolder)
            Divider()
            Button("Properties") { window?.showProperties() }
                .keyboardShortcut("i")
                .disabled(window == nil)
        }

        CommandGroup(replacing: .saveItem) {
            Button("Close Tab") {
                if let window { window.closeActiveTab() } else { NSApp.keyWindow?.performClose(nil) }
            }
                .keyboardShortcut("w")
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .pasteboard) {
            Button("Cut") {
                if TextEditing.forward(#selector(NSText.cut(_:))) { return }
                if let t = tab { t.copy(t.selectedItems.map(\.url), cut: true) }
            }
            .keyboardShortcut("x")
            Button("Copy") {
                if TextEditing.forward(#selector(NSText.copy(_:))) { return }
                if let t = tab { t.copy(t.selectedItems.map(\.url), cut: false) }
            }
            .keyboardShortcut("c")
            Button("Paste") {
                if TextEditing.forward(#selector(NSText.paste(_:))) { return }
                tab?.paste()
            }
            .keyboardShortcut("v")
            Button("Copy Location") {
                guard let t = tab else { return }
                let paths = t.selection.isEmpty ? (t.location.folderURL.map { [$0.path] } ?? []) : t.selectedItems.map(\.url.path)
                guard !paths.isEmpty else { return }   // Recent or Starred with nothing selected: keep the clipboard
                FileClipboard.shared.copyText(paths.joined(separator: "\n"))
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            Divider()
            Button("Select All") {
                if TextEditing.forward(#selector(NSText.selectAll(_:))) { return }
                tab?.selectAll()
            }
            .keyboardShortcut("a")
            Button("Invert Selection") {
                guard let t = tab else { return }
                t.selection = Set(t.displayedItems.map(\.url)).subtracting(t.selection)
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
        }

        CommandGroup(after: .toolbar) {
            Button("as List") { tab?.setViewMode(.list) }.keyboardShortcut("1")
            Button("as Grid") { tab?.setViewMode(.grid) }.keyboardShortcut("2")
            Divider()
            Toggle("Show Hidden Files", isOn: Binding(get: { Library.shared.showHidden },
                                                      set: { Library.shared.showHidden = $0 }))
                .keyboardShortcut(".", modifiers: [.command, .shift])
            Menu("Sort By") {
                ForEach(SortKey.allCases) { k in
                    Toggle(k.title, isOn: Binding(get: { tab?.sortKey == k }, set: { _ in tab?.sortKey = k }))
                }
                Divider()
                Toggle("Reversed Order", isOn: Binding(get: { !(tab?.sortAscending ?? true) },
                                                      set: { tab?.sortAscending = !$0 }))
                Toggle("Folders Before Files", isOn: Binding(get: { Library.shared.foldersFirst },
                                                            set: { Library.shared.foldersFirst = $0 }))
            }
            Divider()
            Button("Zoom In") { window?.zoom(1) }.keyboardShortcut("=")
            Button("Zoom Out") { window?.zoom(-1) }.keyboardShortcut("-")
            Button("Reset Zoom") { window?.zoom(0) }.keyboardShortcut("0")
            Divider()
            Button("Reload") { tab?.reload() }.keyboardShortcut("r")
            Divider()
        }

        CommandMenu("Go") {
            Button("Back") { tab?.goBack() }
                .keyboardShortcut("[")
                .disabled(!(tab?.canGoBack ?? false))
            Button("Forward") { tab?.goForward() }
                .keyboardShortcut("]")
                .disabled(!(tab?.canGoForward ?? false))
            Button("Enclosing Folder") {
                if TextEditing.forward(#selector(NSResponder.moveToBeginningOfDocument(_:))) { return }
                tab?.goUp()
            }
            .keyboardShortcut(.upArrow)
            .disabled(!(tab?.canGoUp ?? false))
            Divider()
            Button("Recent") { tab?.go(to: .recent) }.keyboardShortcut("f", modifiers: [.command, .shift])
            Button("Starred") { tab?.go(to: .starred) }
            Button("Home") { tab?.go(to: .home) }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Desktop") { tab?.go(to: .place("Desktop")) }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Documents") { tab?.go(to: .place("Documents")) }.keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Downloads") { tab?.go(to: .place("Downloads")) }.keyboardShortcut("l", modifiers: [.command, .option])
            Button("Trash") { tab?.go(to: .trash) }
            Button("Other Locations") { tab?.go(to: .otherLocations) }.keyboardShortcut("k", modifiers: [.command, .shift])
            Divider()
            Button("Enter Location…") { window?.beginLocationEdit() }.keyboardShortcut("l")
            Button("Go to Folder…") { window?.beginLocationEdit() }.keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Search") { window?.toggleSearch() }.keyboardShortcut("f")
        }

        CommandGroup(before: .windowList) {
            Button("Show Previous Tab") { window?.selectPreviousTab() }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Show Next Tab") { window?.selectNextTab() }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Divider()
        }

        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { window?.showShortcuts = true }
                .keyboardShortcut("/", modifiers: [.command, .shift])
        }
    }
}
