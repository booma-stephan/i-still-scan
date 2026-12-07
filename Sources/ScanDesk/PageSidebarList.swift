import AppKit
import SwiftUI

struct PageSidebarList: NSViewRepresentable {
    let pages: [DocumentPage]
    let revision: UInt64
    let recognizingPageIDs: Set<UUID>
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
        private var revision: UInt64?
        private var indices: [UUID: Int] = [:]
        private var showingWaitingRow = false

        init(_ sidebar: PageSidebarList) { self.sidebar = sidebar }

        func update(_ table: NSTableView, with newSidebar: PageSidebarList) {
            let previousPrimary = sidebar.primaryID
            let changedOCR = sidebar.recognizingPageIDs.symmetricDifference(newSidebar.recognizingPageIDs)
            sidebar = newSidebar
            let changedRows = revision != sidebar.revision || showingWaitingRow != sidebar.waitingForPage
            syncingSelection = true
            defer { syncingSelection = false }
            var reload = IndexSet()
            if changedRows {
                let versions = sidebar.pages.map(\.version)
                let oldCount = visibleVersions.count + (showingWaitingRow ? 1 : 0)
                let newCount = versions.count + (sidebar.waitingForPage ? 1 : 0)
                let shared = min(oldCount, newCount)
                reload = IndexSet((0..<shared).filter { row in
                    guard visibleVersions.indices.contains(row), versions.indices.contains(row) else { return true }
                    return visibleVersions[row] != versions[row]
                })
                visibleVersions = versions
                indices = Dictionary(uniqueKeysWithValues: versions.enumerated().map { ($0.element.id, $0.offset) })
                revision = sidebar.revision
                showingWaitingRow = sidebar.waitingForPage
                if oldCount != newCount { table.noteNumberOfRowsChanged() }
            }
            reload.formUnion(IndexSet(changedOCR.compactMap { indices[$0] }))
            if !reload.isEmpty { table.reloadData(forRowIndexes: reload, columnIndexes: IndexSet(integer: 0)) }
            let rows = IndexSet(sidebar.selectedIDs.compactMap { indices[$0] })
            if table.selectedRowIndexes != rows { table.selectRowIndexes(rows, byExtendingSelection: false) }
            if let primary = sidebar.primaryID, let row = indices[primary], changedRows || previousPrimary != primary {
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
            let recognizing = page.map { sidebar.recognizingPageIDs.contains($0.id) } ?? false
            cell.update(page: page, number: row + 1, recognizing: recognizing)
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
                return try PageFilePromise(page: page, number: row + 1, pageCount: sidebar.pages.count,
                                           cleanCopy: NSEvent.modifierFlags.contains(.option)).provider()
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
    private let host = NSHostingView(rootView: ThumbnailRow(page: nil, number: 1, recognizing: false))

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

    func update(page: DocumentPage?, number: Int, recognizing: Bool) {
        host.rootView = ThumbnailRow(page: page, number: number, recognizing: recognizing)
        if let page {
            let status = recognizing ? ", OCR in progress" : ""
            setAccessibilityLabel("Page \(number), \(page.name)\(status)")
            let details = "Drag to copy this page. Original photos include their metadata. Option-drag for an image-only PDF."
            toolTip = page.name + (recognizing ? "\nOCR in progress" : "") + "\n" + details
        } else {
            setAccessibilityLabel("Waiting for page \(number)")
            toolTip = nil
        }
    }
}

private struct ThumbnailRow: View {
    let page: DocumentPage?
    let number: Int
    let recognizing: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: ScanDeskStyle.tight) {
            PageThumbnail(page: page, size: .compact).id(page?.version)
                .overlay {
                    if page == nil {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Receiving page")
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if recognizing {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("OCR in progress")
                            Text("OCR")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(ScanDeskStyle.accent(colorScheme))
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(ScanDeskStyle.window, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(ScanDeskStyle.accent(colorScheme).opacity(0.55))
                        }
                        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                        .padding(4)
                    }
                }
            Text(page == nil ? "Waiting for page \(number)…" : "Page \(number)")
                .font(ScanDeskStyle.metadata.monospacedDigit())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
