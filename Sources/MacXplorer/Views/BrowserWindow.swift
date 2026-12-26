import SwiftUI
import AppKit

enum HeaderFocus: Hashable { case location, search }

struct BrowserWindowView: View {
    @Bindable var model: WindowModel
    @Environment(\.openWindow) private var openWindow
    @FocusState private var focus: HeaderFocus?

    var body: some View {
        let tab = model.activeTab
        NavigationSplitView {
            SidebarView(model: model, tab: tab)
                .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 320)
        } detail: {
            DetailView(model: model, tab: tab)
        }
        .toolbar { toolbar(tab) }
        .toolbar(removing: .title)
        .navigationTitle(tab.title)
        .background(WindowAccessor { model.attach($0) })
        .onAppear {
            model.openWindowHandler = { url in openWindow(value: WindowSeed(path: url.path)) }
            model.start()
        }
        .onDisappear { model.teardown() }
        .onChange(of: model.searchFocusToken) {
            focus = .search
            model.moveCaretToEnd()
        }
        .onChange(of: model.locationFocusToken) { focus = .location }
        .onChange(of: focus) { old, new in
            if old == .location && new != .location { model.activeTab.editingLocation = false }
        }
        .onChange(of: model.activeTabID) { model.activeTab.start() }
        .modifier(DialogsModifier(model: model))
    }

    private var pathBarWidth: CGFloat {
        let trailing: CGFloat = 268 + (Operations.shared.transfers.isEmpty && Operations.shared.running == 0 ? 0 : 36)
        return max(164, model.detailWidth - 112 - trailing)
    }

    @ToolbarContentBuilder
    private func toolbar(_ tab: TabModel) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { tab.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!tab.canGoBack)
                .help("Back")
            Button { tab.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!tab.canGoForward)
                .help("Forward")
            Button { tab.reload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(tab.location == .otherLocations)
                .help("Reload (⌘R)")
                .accessibilityLabel("Reload")
        }

        ToolbarItem(placement: .navigation) {
            // Toolbar items don't stretch on their own, so size the bar to the room left in the detail column.
            HeaderCenter(tab: tab, model: model, focus: $focus)
                .frame(width: pathBarWidth)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if !Operations.shared.transfers.isEmpty {
                OperationsButton(model: model)
            } else if Operations.shared.running > 0 {
                ProgressView().controlSize(.small).help("Working…")
            }
            Button { model.toggleSearch() } label: {
                Image(systemName: "magnifyingglass")
            }
            .disabled(!tab.canSearch)
            .help("Search (⌘F, or just start typing)")
            .background(tab.searchActive ? RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.1)) : nil)

            Picker("View", selection: Binding(get: { tab.viewMode }, set: { tab.setViewMode($0) })) {
                Image(systemName: "list.bullet").tag(ViewMode.list).help("List view (⌘1)")
                Image(systemName: "square.grid.2x2").tag(ViewMode.grid).help("Grid view (⌘2)")
            }
            .pickerStyle(.segmented)
            .disabled(tab.location == .otherLocations)

            ViewOptionsMenu(tab: tab, model: model)
            MainMenu(tab: tab, model: model)
        }
    }
}

// MARK: - Detail pane

struct DetailView: View {
    let model: WindowModel
    let tab: TabModel

    var body: some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { model.detailWidth = $0 }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if model.tabs.count > 1 {
                TabBar(model: model)
                Divider()
            }
            if tab.searchActive {
                SearchFilterBar(tab: tab)
                Divider()
            }
            if tab.location.isTrash && !tab.items.isEmpty {
                TrashBanner(model: model)
                Divider()
            }
            MainContent(tab: tab)
                .overlay(alignment: .bottomTrailing) { StatusOverlay(tab: tab) }
                .overlay(alignment: .bottom) { ToastView(model: model) }
            OperationsStrip(model: model)
        }
        .animation(.snappy(duration: 0.2), value: model.toast)
        .animation(.snappy(duration: 0.25), value: Operations.shared.hasActiveTransfers)
    }
}

struct MainContent: View {
    let tab: TabModel

    var body: some View {
        Group {
            if tab.location == .otherLocations {
                OtherLocationsView(tab: tab)
            } else if let err = tab.errorMessage {
                ContentUnavailableView {
                    Label("Unable to Open “\(tab.title)”", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(err)
                } actions: {
                    if tab.location.isTrash {
                        Button("Open Privacy Settings") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                                NSWorkspace.shared.open(u)
                            }
                        }
                    }
                }
            } else if tab.displayedItems.isEmpty {
                if tab.isLoading || tab.isSearching {
                    ProgressView().controlSize(.large)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture { tab.clearSelectionFromBackground() }
                        .contextMenu { BackgroundMenu(tab: tab) }
                }
            } else if tab.viewMode == .grid {
                GridContent(tab: tab)
            } else {
                ListContent(tab: tab)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let folder = tab.location.folderURL else { return false }
            return tab.handleDrop(providers, into: folder)
        }
    }

    @ViewBuilder private var emptyState: some View {
        if tab.isShowingSearchResults {
            ContentUnavailableView("No Results Found", systemImage: "magnifyingglass",
                                   description: Text("Try a different search."))
        } else if tab.location == .recent {
            ContentUnavailableView("No Recent Files", systemImage: "clock")
        } else if tab.location == .starred {
            ContentUnavailableView("No Starred Files", systemImage: "star",
                                   description: Text("Star files and folders from their context menu to find them here."))
        } else if tab.location.isTrash {
            ContentUnavailableView("Trash is Empty", systemImage: "trash")
        } else {
            ContentUnavailableView("Folder is Empty", systemImage: "folder")
        }
    }
}

// MARK: - Header center: path bar / location entry / search entry

struct HeaderCenter: View {
    @Bindable var tab: TabModel
    let model: WindowModel
    var focus: FocusState<HeaderFocus?>.Binding

    var body: some View {
        Group {
            if tab.searchActive {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(tab.searchPlaceholder, text: $tab.searchText)
                        .textFieldStyle(.plain)
                        .focused(focus, equals: .search)
                        .onExitCommand { tab.endSearch() }
                        .onSubmit {
                            model.nsWindow?.makeFirstResponder(nil)
                            tab.moveCursor(to: 0, extend: false)
                        }
                    if tab.isSearching { ProgressView().controlSize(.small) }
                    if !tab.searchText.isEmpty {
                        Button { tab.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.07)))
            } else if tab.editingLocation {
                HStack(spacing: 6) {
                    Image(systemName: "folder").foregroundStyle(.secondary)
                    TextField("Enter a location, e.g. ~/Documents", text: $tab.locationText)
                        .textFieldStyle(.plain)
                        .focused(focus, equals: .location)
                        .onSubmit { tab.commitLocation() }
                        .onExitCommand { tab.editingLocation = false }
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.07)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.accentColor.opacity(0.6)))
            } else {
                PathBar(tab: tab, model: model)
            }
        }
    }
}

struct PathBar: View {
    let tab: TabModel
    let model: WindowModel

    struct Crumb: Identifiable {
        let url: URL
        let title: String
        let icon: String?
        let isCurrent: Bool
        let isBeyond: Bool
        var id: String { url.path }
    }

    var body: some View {
        // The full-width base is the "click to type a location" area; the crumbs are an overlay so they are
        // measured against the bar's final width (toolbars measure items at their minimum width).
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { model.beginLocationEdit() }
            .accessibilityLabel("Enter location")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.beginLocationEdit() }
            .overlay(alignment: .leading) {
                if let current = tab.location.folderURL {
                    let crumbs = Self.crumbs(current: current, trail: tab.pathTrail)
                    ViewThatFits(in: .horizontal) {
                        crumbRow(crumbs, compact: false)
                        crumbRow(crumbs, compact: true)
                    }
                    .padding(.trailing, 30)
                } else {
                    Label(tab.location.title, systemImage: tab.location.systemImage)
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 10)
                        .allowsHitTesting(false)
                }
            }
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.07)))
        .clipped()
        .help("Click an empty area or press ⌘L to type a location")
    }

    /// Full names when they fit; otherwise ancestors shrink (middle-truncated) and the current folder stays whole.
    private func crumbRow(_ crumbs: [Crumb], compact: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(crumbs.enumerated()), id: \.element.id) { i, c in
                if i > 0 {
                    Image(systemName: "chevron.compact.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 1)
                        .fixedSize()
                }
                CrumbButton(crumb: c, tab: tab, model: model)
                    .fixedSize(horizontal: !compact || c.isCurrent, vertical: false)
                    .layoutPriority(c.isCurrent ? 1 : 0)
            }
        }
        .padding(.horizontal, 3)
    }

    static func crumbs(current: URL, trail: URL?) -> [Crumb] {
        let target = (trail.map { FileNaming.isAncestor(current.path, of: $0.path) } ?? false) ? trail! : current
        let home = Location.homeURL.path
        var comps: [URL] = []
        var u = target.standardizedFileURL
        while true {
            comps.insert(u, at: 0)
            let p = u.path
            if p == home || p == "/" || u.deletingLastPathComponent().path == "/Volumes" { break }
            u = u.deletingLastPathComponent()
        }
        return comps.map { u in
            let p = u.path
            let title: String
            var icon: String?
            if p == home { title = "Home"; icon = "house" }
            else if p == "/" { title = FileManager.default.displayName(atPath: "/"); icon = "internaldrive" }
            else if u.deletingLastPathComponent().path == "/Volumes" { title = u.lastPathComponent; icon = "externaldrive" }
            else { title = u.lastPathComponent }
            return Crumb(url: u, title: title, icon: icon, isCurrent: p == current.path,
                         isBeyond: p.count > current.path.count)
        }
    }
}

struct CrumbButton: View {
    let crumb: PathBar.Crumb
    let tab: TabModel
    let model: WindowModel
    @State private var hovering = false
    @State private var dropTarget = false

    var body: some View {
        Group {
            if crumb.isCurrent {
                Menu {
                    BackgroundMenu(tab: tab)
                } label: {
                    label.font(.system(size: 13, weight: .semibold))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Folder actions")
            } else {
                Button { tab.go(to: .folder(crumb.url)) } label: {
                    label.font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .opacity(crumb.isBeyond ? 0.5 : 1)
                .contextMenu {
                    Button("Open in New Tab") { model.newTab(.folder(crumb.url), activate: false) }
                    Button("Open in New Window") { model.openWindowHandler?(crumb.url) }
                    Divider()
                    Button("Properties") { model.showProperties([crumb.url]) }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.primary.opacity(dropTarget ? 0.18 : (hovering || crumb.isCurrent ? 0.08 : 0))))
        .onHover { hovering = $0 }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { tab.handleDrop($0, into: crumb.url) }
        .accessibilityLabel(crumb.title)
    }

    private var label: some View {
        Group {
            if let icon = crumb.icon {
                Label(crumb.title, systemImage: icon).labelStyle(.titleAndIcon)
            } else {
                Text(crumb.title)
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
    }
}

// MARK: - Toolbar menus

struct ViewOptionsMenu: View {
    let tab: TabModel
    let model: WindowModel

    var body: some View {
        let lib = Library.shared
        Menu {
            Picker("Sort", selection: Binding(get: { tab.sortKey }, set: { tab.sortKey = $0 })) {
                ForEach(SortKey.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Toggle("Reversed Order", isOn: Binding(get: { !tab.sortAscending }, set: { tab.sortAscending = !$0 }))
            Divider()
            Toggle("Show Hidden Files", isOn: Binding(get: { lib.showHidden }, set: { lib.showHidden = $0 }))
            Toggle("Folders Before Files", isOn: Binding(get: { lib.foldersFirst }, set: { lib.foldersFirst = $0 }))
            Divider()
            Button("Zoom In") { model.zoom(1) }
            Button("Zoom Out") { model.zoom(-1) }
            Button("Reset Zoom") { model.zoom(0) }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .help("View options")
    }
}

struct MainMenu: View {
    let tab: TabModel
    let model: WindowModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Button("New Window") { openWindow(value: WindowSeed(path: tab.location.folderURL?.path)) }
            Button("New Tab") { model.newTab() }
            Divider()
            Button("New Folder…") { model.promptNewFolder() }.disabled(tab.location.folderURL == nil)
            Button(tab.location.folderURL.map { Library.shared.isBookmarked($0) } == true ? "Remove Bookmark" : "Bookmark This Location") {
                tab.bookmarkCurrent()
            }
            .disabled(tab.location.folderURL == nil)
            Divider()
            Button("Undo") { model.undo() }
            Button("Redo") { model.undoManager?.redo() }
            Divider()
            Button("Properties") { model.showProperties(tab.location.folderURL.map { [$0] }) }
                .disabled(tab.location.folderURL == nil)
            Divider()
            SettingsLink { Text("Preferences…") }
            Button("Keyboard Shortcuts") { model.showShortcuts = true }
            Button("About MacXplorer") { NSApp.orderFrontStandardAboutPanel(nil) }
        } label: {
            Image(systemName: "line.3.horizontal")
        }
        .help("Main menu")
    }
}

// MARK: - Tabs

struct TabBar: View {
    let model: WindowModel

    var body: some View {
        HStack(spacing: 0) {
            ForEach(model.tabs) { t in
                TabChip(tab: t, active: t.id == model.activeTabID,
                        select: { model.activeTabID = t.id },
                        close: { model.closeTab(t.id) })
                if t.id != model.tabs.last?.id {
                    Divider().frame(height: 16)
                }
            }
            Button { model.newTab() } label: { Image(systemName: "plus") }
                .buttonStyle(.borderless)
                .frame(width: 32)
                .help("New Tab (⌘T)")
        }
        .frame(height: 30)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
    }
}

struct TabChip: View {
    let tab: TabModel
    let active: Bool
    let select: () -> Void
    let close: () -> Void
    @State private var hovering = false
    @State private var dropTarget = false

    var body: some View {
        ZStack {
            HStack(spacing: 5) {
                Image(systemName: tab.location.systemImage).font(.system(size: 11)).foregroundStyle(.secondary)
                Text(tab.title)
                    .font(.system(size: 12, weight: active ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 26)
            HStack {
                if hovering || active {
                    Button(action: close) {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            .frame(width: 16, height: 16)
                    }
                    .buttonStyle(.borderless)
                    .help("Close Tab (⌘W)")
                }
                Spacer()
            }
            .padding(.leading, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(active ? Color(nsColor: .controlBackgroundColor) : (dropTarget || hovering ? Color.primary.opacity(0.05) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { hovering = $0 }
        .onDrop(of: [.fileURL], isTargeted: $dropTarget) { providers in
            guard let folder = tab.location.folderURL else { return false }
            return tab.handleDrop(providers, into: folder)
        }
    }
}

// MARK: - Bars and overlays

struct SearchFilterBar: View {
    @Bindable var tab: TabModel

    var body: some View {
        HStack(spacing: 14) {
            Picker("What", selection: $tab.searchKind) {
                ForEach(SearchKind.allCases) { Text($0.title).tag($0) }
            }
            .fixedSize()
            if tab.location.folderURL != nil {
                Toggle("Search file contents", isOn: $tab.fullTextSearch)
                    .toggleStyle(.checkbox)
                    .help("Uses Spotlight to search inside files")
            }
            Spacer()
            if tab.isShowingSearchResults && !tab.isSearching {
                Text(tab.searchCount)
                    .foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

struct TrashBanner: View {
    let model: WindowModel

    var body: some View {
        HStack {
            Text("Trash").font(.headline)
            Spacer()
            Button("Empty…") { model.emptyTrashPrompt = true }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

struct StatusOverlay: View {
    let tab: TabModel

    var body: some View {
        if let text = tab.statusText {
            Text(text)
                .font(.callout)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                .padding(10)
                .allowsHitTesting(false)
        }
    }
}

struct ToastView: View {
    let model: WindowModel

    var body: some View {
        if let toast = model.toast {
            HStack(spacing: 12) {
                Text(toast.message).lineLimit(1)
                if toast.canUndo {
                    Button("Undo") { model.undo() }
                }
                Button { model.toast = nil } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.1)))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .id(toast.id)
        }
    }
}

// MARK: - Dialogs

struct DialogsModifier: ViewModifier {
    @Bindable var model: WindowModel
    /// Gives each question a new name field: SwiftUI shows a used one empty if it has the same text as last time.
    @State private var closed = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: model.newFolderPrompt || model.newFilePrompt || model.renamePrompt) { _, open in
                if !open { closed += 1 }
            }
            .alert("New Folder", isPresented: $model.newFolderPrompt) {
                TextField("Folder name", text: $model.nameField).id(closed)
                Button("Create") { model.activeTab.createFolder(named: model.nameField) }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            }
            .alert("New Document", isPresented: $model.newFilePrompt) {
                TextField("File name", text: $model.nameField).id(closed)
                Button("Create") { model.activeTab.createFile(named: model.nameField, template: model.newFileTemplate) }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            }
            .alert("Rename", isPresented: $model.renamePrompt) {
                TextField("Name", text: $model.nameField).id(closed)
                Button("Rename") { if let u = model.renameURL { model.activeTab.rename(u, to: model.nameField) } }
                    .keyboardShortcut(.defaultAction)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Rename “\(model.renameURL?.lastPathComponent ?? "")”")
            }
            .alert(model.extensionChange.map { $0.new.isEmpty ? "Remove the extension “.\($0.old)”?" : "Change the extension from “.\($0.old)” to “.\($0.new)”?" } ?? "",
                   isPresented: Binding(get: { model.extensionChange != nil }, set: { if !$0 { model.extensionChange = nil } }),
                   presenting: model.extensionChange) { c in
                Button("Keep .\(c.old)") { model.activeTab.rename(c.url, to: c.kept, confirmed: true) }
                    .keyboardShortcut(.defaultAction)
                Button(c.new.isEmpty ? "Remove" : "Use .\(c.new)") { model.activeTab.rename(c.url, to: c.name, confirmed: true) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("The file may then open in another app, or not at all.")
            }
            .alert(model.deleteURLs.count == 1 ? "Permanently delete “\(model.deleteURLs[0].lastPathComponent)”?"
                                               : "Permanently delete \(model.deleteURLs.count) selected items?",
                   isPresented: $model.deletePrompt) {
                Button("Delete", role: .destructive) { model.activeTab.deletePermanently(model.deleteURLs) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text((model.deleteNoTrash ? "This drive has no Trash. " : "") + "If you delete an item, it will be permanently lost.")
            }
            .alert("Empty all items from Trash?", isPresented: $model.emptyTrashPrompt) {
                Button("Empty Trash", role: .destructive) { model.activeTab.emptyTrash() }
                Button("Cancel", role: .cancel) {}
            } message: {
                // Other drives have their own trash, which is emptied too but isn't listed in the Trash.
                let others = Volumes.shared.list.filter { !$0.isRoot }.map(\.name).joined(separator: ", ")
                Text("All items in the Trash will be permanently deleted."
                     + (others.isEmpty ? "" : " So will items trashed on other drives, which aren’t shown in the Trash: \(others)."))
            }
            .alert("Oops! Something went wrong.",
                   isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.errorMessage ?? "")
            }
            .sheet(item: $model.properties) { req in PropertiesView(urls: req.urls) }
            .sheet(isPresented: $model.showShortcuts) { ShortcutsView() }
    }
}

// MARK: - NSWindow access

struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    final class Probe: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let w = window { onWindow?(w) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let v = Probe()
        v.onWindow = onWindow
        return v
    }

    func updateNSView(_ v: Probe, context: Context) {
        v.onWindow = onWindow
        if let w = v.window { DispatchQueue.main.async { onWindow(w) } }
    }
}
