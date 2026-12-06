import AppKit
import SwiftUI

struct PageSidebarList: NSViewRepresentable {
    let pages: [DocumentPage]
    let selectedIDs: Set<UUID>
    let primaryID: UUID?
    let waitingForPage: Bool
    let canDragPages: Bool
    let onSelection: (Set<UUID>, UUID?) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = NSTableView()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Thumbnail"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .sourceList
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.rowHeight = ScanDeskPageTile.Size.compact.height + 30
        table.allowsMultipleSelection = true
        table.setAccessibilityLabel("Pages")
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.delegate = context.coordinator
        table.dataSource = context.coordinator

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        context.coordinator.update(table, with: self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private var sidebar: PageSidebarList
        private var syncingSelection = false
        private var visibleVersions: [DocumentPage.Version] = []
        private var showingWaitingRow = false

        init(_ sidebar: PageSidebarList) { self.sidebar = sidebar }

        func update(_ table: NSTableView, with newSidebar: PageSidebarList) {
            let previousPrimary = sidebar.primaryID
            sidebar = newSidebar
            let versions = sidebar.pages.map(\.version)
            let ids = versions.map(\.id)
            let changedRows = versions != visibleVersions || showingWaitingRow != sidebar.waitingForPage
            syncingSelection = true
            defer { syncingSelection = false }
            if changedRows {
                visibleVersions = versions
                showingWaitingRow = sidebar.waitingForPage
                table.reloadData()
            }
            let rows = IndexSet(ids.indices.filter { sidebar.selectedIDs.contains(ids[$0]) })
            if table.selectedRowIndexes != rows {
                table.selectRowIndexes(rows, byExtendingSelection: false)
            }
            if let primary = sidebar.primaryID, let row = ids.firstIndex(of: primary),
               changedRows || previousPrimary != primary {
                table.scrollRowToVisible(row)
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            sidebar.pages.count + (sidebar.waitingForPage ? 1 : 0)
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("Page thumbnail")
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? ThumbnailCell ?? ThumbnailCell()
            cell.identifier = identifier
            let page = sidebar.pages.indices.contains(row) ? sidebar.pages[row] : nil
            cell.update(page: page, number: row + 1)
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            sidebar.pages.indices.contains(row)
        }

        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection indexes: IndexSet) -> IndexSet {
            indexes.intersection(IndexSet(integersIn: sidebar.pages.indices))
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncingSelection, let table = notification.object as? NSTableView else { return }
            let ids = Set(table.selectedRowIndexes.compactMap { page(at: $0)?.id })
            sidebar.onSelection(ids, page(at: table.selectedRow)?.id)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard sidebar.canDragPages, let page = page(at: row) else { return nil }
            do {
                return try PageFilePromise(page: page, number: row + 1, pageCount: sidebar.pages.count).provider()
            } catch {
                let report = sidebar.onError
                Task { @MainActor in report("Could not drag page \(row + 1). \(error.localizedDescription)") }
                return nil
            }
        }

        private func page(at row: Int) -> DocumentPage? {
            sidebar.pages.indices.contains(row) ? sidebar.pages[row] : nil
        }
    }
}

private final class ThumbnailCell: NSTableCellView {
    private let host = NSHostingView(rootView: ThumbnailRow(page: nil, number: 1))

    init() {
        super.init(frame: .zero)
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    // Let NSTableView handle selection and dragging across the whole thumbnail row.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(page: DocumentPage?, number: Int) {
        host.rootView = ThumbnailRow(page: page, number: number)
        toolTip = page?.name
        if let page {
            setAccessibilityLabel("Page \(number), \(page.name)")
        } else {
            setAccessibilityLabel("Waiting for page \(number)")
        }
    }
}

private struct ThumbnailRow: View {
    let page: DocumentPage?
    let number: Int

    var body: some View {
        VStack(spacing: ScanDeskStyle.tight) {
            PageThumbnail(page: page, size: .compact).id(page?.version)
            Text(page == nil ? "Waiting for page \(number)…" : "Page \(number)")
                .font(ScanDeskStyle.metadata.monospacedDigit())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
