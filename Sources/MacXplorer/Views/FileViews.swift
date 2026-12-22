import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Icon

struct IconView: View {
    let item: FileItem
    let size: CGFloat
    var thumbnails = false
    @State private var thumb: NSImage?

    private var fallbackType: UTType {
        item.isDirectory ? .folder : (item.contentType ?? .data)
    }

    var body: some View {
        FileIcon(url: item.url, modified: item.modified, fallback: fallbackType, override: thumb)
            .shadow(color: thumb != nil ? .black.opacity(0.2) : .clear, radius: 1.5, y: 0.5)
            .frame(width: size, height: size)
            .task(id: "\(item.url.path)|\(Int(size))|\(item.modified?.timeIntervalSince1970 ?? 0)|\(thumbnails)") {
                guard thumbnails, item.wantsThumbnail, size >= 32 else { thumb = nil; return }
                thumb = await IconCache.shared.thumbnail(for: item, size: size)
            }
    }
}

/// A file's icon. On slow drives a type icon shows first and the file's own icon replaces it
/// once it has loaded off the main thread, so a busy network share can't freeze the window.
struct FileIcon: View {
    let url: URL
    var modified: Date? = nil
    let fallback: UTType
    var override: NSImage? = nil
    @State private var loaded: NSImage?

    var body: some View {
        let cache = IconCache.shared
        Image(nsImage: override ?? loaded ?? cache.cachedIcon(for: url, modified: modified) ?? cache.generic(fallback))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .task(id: "\(url.path)|\(modified?.timeIntervalSince1970 ?? 0)") {
                loaded = nil
                guard cache.cachedIcon(for: url, modified: modified) == nil else { return }
                let i = await cache.load(url, modified: modified)
                if !Task.isCancelled { loaded = i }
            }
    }
}

struct FolderDrop: ViewModifier {
    let item: FileItem
    let tab: TabModel
    @Binding var targeted: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if item.isDirectory {
            content.onDrop(of: [.fileURL], isTargeted: $targeted) { tab.handleDrop($0, into: item.url) }
        } else {
            content
        }
    }
}

// MARK: - Grid view

/// Dragging a selected item drags the whole selection, like the list view. Needs macOS 26;
/// on older systems a drag carries only the item under the mouse.
struct GridDragContainer: ViewModifier {
    let tab: TabModel

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content
                .dragContainer(for: URL.self, itemID: \.self) { ids in ids }
                .dragContainerSelection(Array(tab.selection))
        } else {
            content
        }
    }
}

struct GridCellDrag: ViewModifier {
    let url: URL

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.draggable(containerItemID: url)
        } else {
            content.onDrag { NSItemProvider(object: url as NSURL) }
        }
    }
}

struct GridContent: View {
    let tab: TabModel
    @State private var band: CGRect?
    @State private var bandBase: Set<URL> = []
    @State private var bandActive = false
    @State private var bandIgnored = false

    private let hs: CGFloat = 6
    private let vs: CGFloat = 10
    private let pad: CGFloat = 12

    var body: some View {
        let icon = Library.shared.gridIconSize
        let cw = max(icon + 40, 96)
        let ch = icon + 48
        GeometryReader { geo in
            let cols = max(1, Int((geo.size.width - pad * 2 + hs) / (cw + hs)))
            let gw = CGFloat(cols) * cw + CGFloat(cols - 1) * hs
            let x0 = (geo.size.width - gw) / 2
            let items = tab.displayedItems
            ScrollViewReader { proxy in
                ScrollView {
                    ZStack(alignment: .topLeading) {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(cw), spacing: hs), count: cols), spacing: vs) {
                            ForEach(items) { item in
                                GridCell(item: item, tab: tab, iconSize: icon, width: cw, height: ch,
                                         selected: tab.selection.contains(item.url))
                                    .id(item.url)
                            }
                        }
                        .frame(width: gw)
                        .modifier(GridDragContainer(tab: tab))
                        .padding(.vertical, pad)
                        .frame(maxWidth: .infinity, alignment: .top)

                        if let band {
                            Rectangle()
                                .fill(Color.accentColor.opacity(0.15))
                                .overlay(Rectangle().stroke(Color.accentColor.opacity(0.8), lineWidth: 1))
                                .frame(width: band.width, height: band.height)
                                .offset(x: band.minX, y: band.minY)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(minHeight: geo.size.height, alignment: .top)
                    .contentShape(Rectangle())
                    .coordinateSpace(name: "grid")
                    .onTapGesture { tab.clearSelectionFromBackground() }
                    .gesture(
                        DragGesture(minimumDistance: 4, coordinateSpace: .named("grid"))
                            .onChanged { v in
                                rubberBand(v, items: items, cols: cols, x0: x0, cw: cw, ch: ch)
                            }
                            .onEnded { _ in
                                band = nil
                                bandActive = false
                                bandIgnored = false
                            }
                    )
                    .contextMenu { BackgroundMenu(tab: tab) }
                }
                .onChange(of: cols, initial: true) { _, c in tab.gridColumns = c }
                .onChange(of: tab.cursor, initial: true) { _, c in
                    if let c, tab.selection.contains(c) { proxy.scrollTo(c) }
                }
            }
        }
    }

    private func cellFrame(_ i: Int, cols: Int, x0: CGFloat, cw: CGFloat, ch: CGFloat) -> CGRect {
        let col = i % cols, row = i / cols
        return CGRect(x: x0 + CGFloat(col) * (cw + hs), y: pad + CGFloat(row) * (ch + vs), width: cw, height: ch)
    }

    private func rubberBand(_ v: DragGesture.Value, items: [FileItem], cols: Int, x0: CGFloat, cw: CGFloat, ch: CGFloat) {
        if bandIgnored { return }
        if !bandActive {
            let start = v.startLocation
            let row = Int((start.y - pad) / (ch + vs))
            let col = Int((start.x - x0) / (cw + hs))
            let idx = row * cols + col
            if start.x >= x0, start.y >= pad, col < cols, items.indices.contains(idx),
               cellFrame(idx, cols: cols, x0: x0, cw: cw, ch: ch).contains(start) {
                bandIgnored = true   // drag began on an item: that's a file drag, not a rubber band
                return
            }
            bandActive = true
            let mods = NSEvent.modifierFlags
            bandBase = mods.contains(.command) || mods.contains(.shift) ? tab.selection : []
            tab.window?.clearFirstResponder()
        }
        let r = CGRect(x: min(v.startLocation.x, v.location.x), y: min(v.startLocation.y, v.location.y),
                       width: abs(v.location.x - v.startLocation.x), height: abs(v.location.y - v.startLocation.y))
        band = r
        var sel = bandBase
        let firstRow = max(0, Int((r.minY - pad) / (ch + vs)))
        let lastRow = max(0, Int((r.maxY - pad) / (ch + vs)))
        if firstRow <= lastRow {
            for row in firstRow...lastRow {
                for col in 0..<cols {
                    let i = row * cols + col
                    guard items.indices.contains(i) else { break }
                    if cellFrame(i, cols: cols, x0: x0, cw: cw, ch: ch).intersects(r) { sel.insert(items[i].url) }
                }
            }
        }
        if sel != tab.selection { tab.selection = sel }
    }
}

struct GridCell: View {
    let item: FileItem
    let tab: TabModel
    let iconSize: CGFloat
    let width: CGFloat
    let height: CGFloat
    let selected: Bool
    @State private var dropTarget = false

    var body: some View {
        let lib = Library.shared
        let cut = FileClipboard.shared.isCut(item.url)
        VStack(spacing: 4) {
            IconView(item: item, size: iconSize, thumbnails: lib.showThumbnails)
                .overlay(alignment: .topTrailing) {
                    if lib.isStarred(item.url) {
                        Image(systemName: "star.fill")
                            .font(.system(size: max(10, iconSize / 6)))
                            .foregroundStyle(.yellow)
                            .shadow(color: .black.opacity(0.35), radius: 1)
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if item.isSymlink {
                        Image(systemName: "arrow.turn.up.right")
                            .font(.system(size: max(8, iconSize / 7), weight: .bold))
                            .padding(2)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 3))
                    }
                }
                .padding(5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected || dropTarget ? Color.primary.opacity(0.12) : .clear))
            Text(item.name)
                .font(.system(size: 12))
                .lineLimit(2)
                .truncationMode(.middle)
                .multilineTextAlignment(.center)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(selected ? Color.accentColor : .clear))
            Spacer(minLength: 0)
        }
        .frame(width: width, height: height, alignment: .top)
        .opacity(cut ? 0.45 : 1)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { tab.open([item]) }
        .simultaneousGesture(TapGesture().onEnded { tab.click(item, modifiers: NSEvent.modifierFlags) })
        .modifier(GridCellDrag(url: item.url))
        .modifier(FolderDrop(item: item, tab: tab, targeted: $dropTarget))
        .contextMenu { ItemMenu(items: tab.targets(for: item), tab: tab) }
        .help(item.name)
    }
}

// MARK: - List view

struct ListContent: View {
    @Bindable var tab: TabModel
    /// Column widths; each folder keeps its own (see `Library.columns(for:)`).
    @State private var columns = TableColumnCustomization<FileItem>()
    @State private var columnsPlace: String?

    /// Sits behind the table, to find it by.
    @State private var marker = NSView()

    var body: some View {
        table
            .background(ViewHolder(view: marker))
            .onChange(of: tab.cursor, initial: true) { _, c in
                guard let c, tab.selection.contains(c) else { return }
                // Not with ScrollViewReader: it stops short of rows that weren't drawn yet, and in a big folder that just
                // opened it doesn't find them at all. Later, once the table has the new rows.
                DispatchQueue.main.async {
                    guard let row = tab.displayedItems.firstIndex(where: { $0.url == c }),
                          let table = marker.nearestTable, row < table.numberOfRows else { return }
                    // Twice, and first to the row after it: rows grow when they are laid out, which moves this one down.
                    for r in [min(row + 1, table.numberOfRows - 1), row] {
                        table.scrollRowToVisible(r)
                        table.layoutSubtreeIfNeeded()
                    }
                }
            }
    }

    private var table: some View {
        let iconSize = Library.shared.listIconSize
        return Table(of: FileItem.self, selection: $tab.selection, sortOrder: sortOrder, columnCustomization: $columns) {
            TableColumn("Name", value: \FileItem.name) { item in
                NameCell(item: item, tab: tab, iconSize: iconSize)
            }
            .width(min: 180, ideal: 340)
            .customizationID("name")
            TableColumn("Size", value: \FileItem.sortSize) { item in
                Text(item.sizeDescription).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 60, ideal: 90, max: 160)
            .customizationID("size")
            TableColumn("Type", value: \FileItem.kind) { item in
                Text(item.kind).foregroundStyle(.secondary).lineLimit(1)
            }
            .width(min: 80, ideal: 150)
            .customizationID("type")
            TableColumn("Modified", value: \FileItem.sortDate) { item in
                Text(Fmt.date(item.modified)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 80, ideal: 130)
            .customizationID("modified")
            TableColumn("") { item in
                StarToggle(url: item.url)
            }
            .width(26)
            .customizationID("star")
        } rows: {
            ForEach(tab.displayedItems) { item in
                TableRow(item)
                    .itemProvider { NSItemProvider(object: item.url as NSURL) }
            }
        }
        .contextMenu(forSelectionType: URL.self) { urls in
            if urls.isEmpty {
                BackgroundMenu(tab: tab)
            } else {
                ItemMenu(items: tab.items(for: urls), tab: tab)
            }
        } primaryAction: { urls in
            tab.open(tab.items(for: urls))
        }
        .onAppear { loadColumns() }
        .onChange(of: tab.sortPlace) { loadColumns() }
        .onChange(of: columns) {
            // Only save changes made in this folder, not the switch to another folder's layout.
            guard let place = columnsPlace, place == tab.sortPlace,
                  let data = try? JSONEncoder().encode(columns) else { return }
            Library.shared.rememberColumns(data, for: place)
        }
    }

    private func loadColumns() {
        let place = tab.sortPlace
        columnsPlace = nil
        if let data = Library.shared.columns(for: place),
           let saved = try? JSONDecoder().decode(TableColumnCustomization<FileItem>.self, from: data) {
            columns = saved
        } else {
            columns = TableColumnCustomization<FileItem>()
        }
        // Start saving once the loaded layout has been applied.
        DispatchQueue.main.async { columnsPlace = place }
    }

    private var sortOrder: Binding<[KeyPathComparator<FileItem>]> {
        Binding(get: {
            let order: SortOrder = tab.sortAscending ? .forward : .reverse
            switch tab.sortKey {
            case .name: return [KeyPathComparator(\FileItem.name, order: order)]
            case .size: return [KeyPathComparator(\FileItem.sortSize, order: order)]
            case .type: return [KeyPathComparator(\FileItem.kind, order: order)]
            case .modified: return [KeyPathComparator(\FileItem.sortDate, order: order)]
            }
        }, set: { new in
            guard let c = new.first else { return }
            let key: SortKey
            if c.keyPath == \FileItem.sortSize { key = .size }
            else if c.keyPath == \FileItem.kind { key = .type }
            else if c.keyPath == \FileItem.sortDate { key = .modified }
            else { key = .name }
            if tab.sortKey != key { tab.sortKey = key }
            let asc = c.order == .forward
            if tab.sortAscending != asc { tab.sortAscending = asc }
        })
    }
}

struct NameCell: View {
    let item: FileItem
    let tab: TabModel
    let iconSize: CGFloat
    @State private var dropTarget = false

    var body: some View {
        HStack(spacing: 6) {
            IconView(item: item, size: iconSize, thumbnails: Library.shared.showThumbnails && iconSize >= 32)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                if tab.showsLocationColumn {
                    Text(item.parentDisplay)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            if item.isSymlink {
                Image(systemName: "arrow.turn.up.right").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .opacity(FileClipboard.shared.isCut(item.url) ? 0.45 : 1)
        .padding(.vertical, 1)
        .background {
            if dropTarget { RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.25)) }
        }
        .modifier(FolderDrop(item: item, tab: tab, targeted: $dropTarget))
    }
}

struct StarToggle: View {
    let url: URL
    @State private var hovering = false

    var body: some View {
        let starred = Library.shared.isStarred(url)
        Button { Library.shared.toggleStar([url]) } label: {
            Image(systemName: starred ? "star.fill" : "star")
                .foregroundStyle(starred ? AnyShapeStyle(.yellow) : AnyShapeStyle(.tertiary))
                .opacity(starred || hovering ? 1 : 0.35)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(starred ? "Unstar" : "Star")
    }
}

/// Puts a view made elsewhere into SwiftUI.
private struct ViewHolder: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ v: NSView, context: Context) {}
}

private extension NSView {
    /// The table in the smallest part of the window that also holds this view: the sidebar is a table too.
    var nearestTable: NSTableView? {
        func find(_ v: NSView) -> NSTableView? { v as? NSTableView ?? v.subviews.lazy.compactMap(find).first }
        return sequence(first: self, next: \.superview).lazy.compactMap(find).first
    }
}
