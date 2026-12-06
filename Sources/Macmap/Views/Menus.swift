import SwiftUI
import AppKit

/// Context menu for files/folders (GNOME Files' item menu).
struct ItemMenu: View {
    let items: [FileItem]
    let tab: TabModel

    var body: some View {
        let lib = Library.shared
        let urls = items.map(\.url)
        let single = items.count == 1 ? items.first : nil
        let allDirs = items.allSatisfy(\.isDirectory)
        let inTrash = urls.allSatisfy { $0.deletingLastPathComponent().path == Location.trashURL.path }

        Button("Open") { tab.open(items) }
        if allDirs {
            Button("Open in New Tab") { tab.openInNewTabs(items) }
            Button("Open in New Window") { tab.openInNewWindow(items) }
        }
        if let s = single, !s.isDirectory {
            Menu("Open With") {
                let def = NSWorkspace.shared.urlForApplication(toOpen: s.url)
                ForEach(Actions.openApps(for: s.url), id: \.self) { app in
                    Button(FileManager.default.displayName(atPath: app.path) + (app == def ? " (Default)" : "")) {
                        Actions.open([s.url], with: app)
                    }
                }
                Divider()
                Button("Other Application…") { Actions.chooseApp(for: [s.url]) }
            }
        }
        if let s = single, tab.showsLocationColumn {
            Button("Open Item Location") { tab.openItemLocation(s) }
        }

        Divider()
        Button("Cut") { tab.copy(urls, cut: true) }
        Button("Copy") { tab.copy(urls, cut: false) }
        if let s = single, s.isDirectory {
            Button("Paste Into Folder") { tab.paste(into: s.url) }
                .disabled(!FileClipboard.shared.hasFiles)
        }

        Divider()
        if let s = single {
            Button("Rename…") { tab.window?.promptRename(s.url) }
        }
        if lib.showMakeLink && tab.location.folderURL != nil {
            Button(items.count == 1 ? "Make Link" : "Make Links") { tab.makeLinks(urls) }
        }
        if !inTrash {
            Button("Move to Trash") { tab.trash(urls) }
        }
        if lib.showDeletePermanently || inTrash {
            Button("Delete Permanently…") { tab.window?.confirmDeletePermanently(urls) }
        }

        Divider()
        Button("Compress…") { tab.compress(urls) }
        if let s = single, s.isArchive {
            Button("Extract Here") { tab.extract(s.url) }
        }

        Divider()
        Button(urls.allSatisfy(lib.isStarred) ? "Unstar" : "Star") { lib.toggleStar(urls) }
        if let s = single, s.isDirectory {
            Button(lib.isBookmarked(s.url) ? "Remove from Bookmarks" : "Add to Bookmarks") { lib.toggleBookmark(s.url) }
            Button("Open in Terminal") { Actions.openInTerminal(s.url) }
        }
        Button("Copy Location") { FileClipboard.shared.copyText(urls.map(\.path).joined(separator: "\n")) }
        Button("Show in Finder") { Actions.revealInFinder(urls) }

        Divider()
        Button("Properties") { tab.window?.showProperties(urls) }
    }
}

/// Context menu for empty space and the current-folder button in the path bar.
struct BackgroundMenu: View {
    let tab: TabModel

    var body: some View {
        if let folder = tab.location.folderURL {
            let lib = Library.shared
            Button("New Folder…") { tab.window?.promptNewFolder() }
            Menu("New Document") {
                Button("Empty Document") { tab.window?.promptNewFile() }
                let templates = Self.templates()
                if !templates.isEmpty {
                    Divider()
                    ForEach(templates, id: \.self) { t in
                        Button(t.deletingPathExtension().lastPathComponent) { tab.window?.promptNewFile(template: t) }
                    }
                }
            }
            Divider()
            Button("Paste") { tab.paste(into: folder) }
                .disabled(!FileClipboard.shared.hasFiles)
            Button("Select All") { tab.selectAll() }
            Divider()
            if tab.location.isTrash {
                Button("Empty Trash…") { tab.window?.emptyTrashPrompt = true }
                Divider()
            }
            Button(lib.isBookmarked(folder) ? "Remove from Bookmarks" : "Add to Bookmarks") { tab.bookmarkCurrent() }
            Button("Open in Terminal") { Actions.openInTerminal(folder) }
            Button("Show in Finder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path)
            }
            Button("Copy Location") { FileClipboard.shared.copyText(folder.path) }
            Divider()
            Toggle("Show Hidden Files", isOn: Binding(get: { lib.showHidden }, set: { lib.showHidden = $0 }))
            Divider()
            Button("Properties") { tab.window?.showProperties([folder]) }
        } else {
            Button("Select All") { tab.selectAll() }
            Button("Reload") { tab.reload() }
        }
    }

    /// GNOME-style document templates from ~/Templates.
    static func templates() -> [URL] {
        let dir = Location.homeURL.appendingPathComponent("Templates")
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
