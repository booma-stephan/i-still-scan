import AppKit
import PDFKit
import ScanDeskBridge
import SwiftUI
import UniformTypeIdentifiers

@main
struct ScanDeskApp: App {
    @StateObject private var scanner = ScannerController()
    @StateObject private var document = ScanDocument()
    @StateObject private var localMCP = LocalMCP()
    @StateObject private var signatures = SavedSignatureStore()
    @AppStorage("indraExecutablePath") private var indraPath = ""
    @AppStorage("localMCPEnabled") private var localMCPEnabled = false
    @AppStorage("mcpExportFolder") private var mcpExportFolder = ""

    var body: some Scene {
        Window("Scan Desk", id: "workspace") {
            WorkspaceView(scanner: scanner, document: document, signatures: signatures, localMCP: localMCP, indra: indra)
                .frame(minWidth: 780, minHeight: 560)
                .onAppear {
                    scanner.onFile = { [weak scanDocument = document] url, dpi in
                        scanDocument?.addScan(url, dpi: dpi)
                    }
                    scanner.onFinish = { [weak scanDocument = document, weak activeScanner = scanner] outcome in
                        scanDocument?.finishScan(outcome, scannerStatus: activeScanner?.status ?? "")
                    }
                    scanner.startBrowsing()
                }
                .onChange(of: localMCPEnabled, initial: true) { updateLocalMCP() }
        }
        .defaultSize(width: 1010, height: 720)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { WorkspaceFileCommands() }

        Window("MCP", id: MCPStatusButton.windowID) {
            MCPDashboard(localMCP: localMCP, enabled: $localMCPEnabled, exportFolder: $mcpExportFolder,
                         retry: updateLocalMCP)
                .frame(minWidth: 480, minHeight: 420)
                .onChange(of: localMCPEnabled, initial: true) { updateLocalMCP() }
        }
        .defaultSize(width: 540, height: 500)

        #if DEBUG
        Window("Component Gallery", id: "component-gallery") {
            ComponentGallery()
                .frame(minWidth: 720, minHeight: 500)
        }
        .defaultSize(width: 860, height: 600)
        #endif

        Settings {
            Form {
                Section("OCR") {
                    LabeledContent("Engine", value: "Indra")
                    LabeledContent("Executable") {
                        Text(indra?.path ?? "Choose an Indra OCR executable")
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    Button("Choose Executable…") {
                        let picker = NSOpenPanel()
                        picker.title = "Choose Indra OCR executable"
                        picker.canChooseDirectories = false
                        if picker.runModal() == .OK, let url = picker.url {
                            indraPath = url.path
                        }
                    }
                    if !indraPath.isEmpty {
                        Button("Use Default") { indraPath = "" }
                    }
                }
                SavedSignatureSettings(store: signatures)
                Section("Local MCP") {
                    MCPStatusButton(localMCP: localMCP, title: "Open MCP…")
                }
            }
            .formStyle(.grouped)
            .frame(width: 570, height: 560)
            .onChange(of: localMCPEnabled, initial: true) { updateLocalMCP() }
        }
    }

    private var indra: URL? {
        IndraOCR.executable(configuredPath: indraPath)
    }

    @MainActor
    private func updateLocalMCP() {
        guard localMCPEnabled else {
            localMCP.disable()
            return
        }
        localMCP.enable { [weak document, weak scanner] request in
            guard let document, let scanner else { return ScanReply(error: "Open the Scan Desk workspace.") }
            let defaults = UserDefaults.standard
            let indra = IndraOCR.executable(configuredPath: defaults.string(forKey: "indraExecutablePath") ?? "")
            return document.handleMCP(request, scanner: scanner, indra: indra,
                                      exportFolder: defaults.string(forKey: "mcpExportFolder") ?? "")
        }
    }
}

private struct WorkspaceFileActions: FocusedValueKey {
    typealias Value = Self

    let newDocument: (() -> Void)?
    let importFiles: (() -> Void)?
    let renamePDF: (() -> Void)?
    let savePDF: (() -> Void)?
}

private extension FocusedValues {
    var workspaceFileActions: WorkspaceFileActions? {
        get { self[WorkspaceFileActions.self] }
        set { self[WorkspaceFileActions.self] = newValue }
    }
}

private struct WorkspaceFileCommands: Commands {
    @FocusedValue(\.workspaceFileActions) private var actions

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Document") { actions?.newDocument?() }
                .keyboardShortcut("n").disabled(actions?.newDocument == nil)
            Button("Import Files…") { actions?.importFiles?() }
                .keyboardShortcut("o").disabled(actions?.importFiles == nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Rename PDF…") { actions?.renamePDF?() }.disabled(actions?.renamePDF == nil)
            Button("Save PDF…") { actions?.savePDF?() }
                .keyboardShortcut("s").disabled(actions?.savePDF == nil)
        }
    }
}

@MainActor
final class ScanDocument: ObservableObject {
    struct PDFNameSuggestion: Equatable {
        let title: String
        let clientName: String
        let pages: [DocumentPage.Version]
    }

    private enum PDFOperation {
        case export
        case selectionExport
        case share
        case mcpExport
    }

    private struct PDFCacheKey: Equatable, Sendable {
        let pages: [DocumentPage.Version]
        let indra: URL?
        let compression: PDFExport.Compression
        let flattenMarkup: Bool
    }

    private struct PreparedPDF: Sendable {
        let key: PDFCacheKey
        let url: URL
        let result: PDFExport.Result
    }

    private struct ScanPass {
        let startIndex: Int
        let oneSided: Bool
        let jobID: UUID?
        var unreadablePage = false
    }

    private struct PageSelection: Equatable {
        var ids: Set<UUID> = []
        var primary: UUID?
    }

    @Published private(set) var pages: [DocumentPage] = []
    @Published private var pageSelection = PageSelection()
    @Published private var pdfOperation: PDFOperation?
    @Published private(set) var importing = false
    @Published private(set) var checkingBlankPages = false
    @Published private(set) var blankReview: BlankPageReview?
    @Published private(set) var redactionReview: RedactionReview?
    @Published private(set) var findingRedactions = false
    @Published private(set) var inlineMarkup: PageMarkupSession?
    @Published private var previousPageEdit: [UUID: DocumentPage] = [:]
    @Published private(set) var recognizingText = false
    @Published private(set) var cancellingPDF = false
    @Published private(set) var exportProgress: PDFExport.Progress?
    @Published private(set) var pdfPreviewURL: URL?
    @Published private(set) var message = ""
    @Published private(set) var pdfNaming: ScanFilename
    @Published private(set) var pdfNameSuggestion: PDFNameSuggestion?
    @Published private var duplexOrder = DuplexOrder()
    @Published var errorMessage: String?
    let workspace: URL?
    private let defaults: UserDefaults
    private var scanPass: ScanPass?
    private static let namingPreference = "pdfNamingOptions"
    private static let compressionPreference = "pdfExportCompression"
    private var documentDate: Date?
    private var lastExport: (pages: [DocumentPage.Version], filename: String?, byteCount: Int64)?
    private var draftPreviewURL: URL?
    private var choosingFiles = false
    private var importSession = UUID()
    private var cachedPDF: PreparedPDF?
    private var exportWorker: Task<PreparedPDF, Error>?
    private var sharedDirectories = Set<String>()
    private var mcpScan: ScanJob?
    private var mcpExport: ScanJob?
    private var mcpOCR: ScanJob?
    private var ocrWorker: Task<[String], Error>?
    private var mcpRedaction: ScanJob?
    private var redactionWorker: Task<RedactionReview, Error>?
    private var blanksToReviewAfterPairing: Set<DocumentPage.Version> = []
    private struct OCRCacheKey: Equatable {
        let pages: [DocumentPage.Version]
        let indra: URL?
    }
    private var ocrKey: OCRCacheKey?
    private var cachedText: [String]?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let options = defaults.data(forKey: Self.namingPreference)
            .flatMap { try? PropertyListDecoder().decode(ScanFilename.Options.self, from: $0) }
        pdfNaming = ScanFilename(options: options ?? .init())
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("scandesk-\(UUID().uuidString)")
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            workspace = directory
        } catch {
            workspace = nil
            errorMessage = error.localizedDescription
        }
    }

    deinit {
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
    }

    var selection: UUID? {
        get { pageSelection.primary }
        set { selectPages(newValue.map { [$0] } ?? [], primary: newValue) }
    }
    var selectedPageIDs: Set<UUID> { pageSelection.ids }
    var selectedIndex: Int? { pages.firstIndex { $0.id == selection } }
    var canUndoDuplex: Bool { duplexOrder.canUndo }
    var canApplyDuplex: Bool { canUndoDuplex || duplexOrder.pairing(in: pages) != nil }
    var hasUnexportedPages: Bool { !pages.isEmpty && pages.map(\.version) != lastExport?.pages }
    var exportedByteCount: Int64? { hasUnexportedPages ? nil : lastExport?.byteCount }
    var exporting: Bool { pdfOperation != nil }
    var preparingShare: Bool { pdfOperation == .share }
    var exportingSelection: Bool { pdfOperation == .selectionExport }
    var busy: Bool { exporting || importing || recognizingText || checkingBlankPages || findingRedactions }
    var hasRedactions: Bool { pages.contains(where: \.hasRedactions) }
    var canUndoPageEdit: Bool { !previousPageEdit.isEmpty }
    var selectedPagesHaveEdits: Bool {
        pages.contains { selectedPageIDs.contains($0.id) && !$0.adjustments.isOriginal }
    }
    var filenameDate: Date { documentDate ?? .now }
    var pdfFilename: String {
        if !pages.isEmpty, !hasUnexportedPages, let filename = lastExport?.filename { return filename }
        return pdfNaming.filename(date: filenameDate, pageCount: pages.count, redacted: hasRedactions) ?? ScanFilename.defaultFilename
    }

    func selectPages(_ ids: Set<UUID>, primary: UUID?) {
        let selected = pages.lazy.map(\.id).filter { ids.contains($0) }
        let valid = Set(selected)
        let anchor = primary.flatMap { valid.contains($0) ? $0 : nil } ?? selected.first
        let next = PageSelection(ids: valid, primary: anchor)
        if next != pageSelection { pageSelection = next }
    }

    func selectWorkspacePages(_ ids: Set<UUID>, primary: UUID?) {
        guard let session = inlineMarkup, ids != [session.page.id] else {
            selectPages(ids, primary: primary)
            return
        }
        guard finishMarkup() else { return }
        selectPages(ids, primary: primary)
        beginMarkup()
    }

    func beginMarkup() {
        guard inlineMarkup == nil, !busy, !choosingFiles, scanPass == nil,
              selectedPageIDs.count == 1, let index = selectedIndex else { return }
        inlineMarkup = PageMarkupSession(page: pages[index])
    }

    @discardableResult
    func finishMarkup() -> Bool {
        guard let session = inlineMarkup else { return true }
        guard !session.hasOverflow else {
            errorMessage = "A text box does not fit on the page. Widen it or use a smaller font before finishing Markup."
            return false
        }
        guard editPageMarkup(session.page.version, markup: session.finished) else {
            errorMessage = "Could not apply the markup. Finish the current operation and try again."
            return false
        }
        inlineMarkup = nil
        return true
    }

    func selectPreviewPage(_ id: UUID) {
        selectPages(selectedPageIDs.contains(id) ? selectedPageIDs : [id], primary: id)
    }

    @discardableResult
    func renamePDF(_ naming: ScanFilename, basedOn suggestion: PDFNameSuggestion? = nil) -> Bool {
        guard !busy, !choosingFiles,
              suggestion.map({ $0.pages == pages.map(\.version) }) ?? true,
              naming.filename(date: filenameDate, pageCount: pages.count) != nil else { return false }
        lastExport?.filename = nil
        pdfNaming = naming
        discardPDFNameSuggestion()
        if let options = try? PropertyListEncoder().encode(naming.options) {
            defaults.set(options, forKey: Self.namingPreference)
        }
        return true
    }

    func discardPDFNameSuggestion() {
        if pdfNameSuggestion != nil { pdfNameSuggestion = nil }
    }

    private var preferredCompression: PDFExport.Compression {
        defaults.string(forKey: Self.compressionPreference)
            .flatMap(PDFExport.Compression.init(rawValue:)) ?? .balanced
    }

    func newDocument() {
        guard scanPass == nil, !busy, !choosingFiles else { return }
        importSession = UUID()
        invalidatePDFPreview()
        var cleanupFailures: [String] = []
        if let workspace {
            do {
                for file in try FileManager.default.contentsOfDirectory(at: workspace, includingPropertiesForKeys: nil)
                    where !sharedDirectories.contains(file.standardizedFileURL.path) {
                    do { try FileManager.default.removeItem(at: file) }
                    catch { cleanupFailures.append(error.localizedDescription) }
                }
            } catch { cleanupFailures.append(error.localizedDescription) }
        }
        pages = []
        selection = nil
        duplexOrder = DuplexOrder()
        blanksToReviewAfterPairing = []
        previousPageEdit = [:]
        lastExport = nil
        documentDate = nil
        pdfNaming.title = ""
        message = ""
        errorMessage = cleanupFailures.isEmpty ? nil : "Could not remove some temporary files. " + cleanupFailures.joined(separator: "\n")
    }

    @discardableResult
    func startScan(using scanner: ScannerController, job: ScanJob? = nil) -> Bool {
        guard let workspace, !busy, !choosingFiles, scanPass == nil, !scanner.isBusy else { return false }
        scanPass = ScanPass(startIndex: pages.count, oneSided: !scanner.automaticDuplex, jobID: job?.id)
        message = ""
        guard scanner.scan(into: workspace) else {
            scanPass = nil
            return false
        }
        if let job { mcpScan = job }
        return true
    }

    func cancelScan(using scanner: ScannerController) {
        guard scanner.canCancel else { return }
        if scanPass?.jobID == mcpScan?.id { mcpScan?.state = .cancelling }
        scanner.cancel()
    }

    func finishScan(_ outcome: ScannerController.ScanOutcome, scannerStatus: String) {
        guard let pass = scanPass else { return }
        scanPass = nil
        let captured = Array(pages.dropFirst(pass.startIndex))
        duplexOrder.record(captured, pairable: outcome == .completed && pass.oneSided && !pass.unreadablePage)
        if let id = pass.jobID, id == mcpScan?.id {
            switch outcome {
            case .completed: mcpScan?.state = pass.unreadablePage ? .failed : .completed
            case .cancelled: mcpScan?.state = .cancelled
            case .failed: mcpScan?.state = .failed
            }
            mcpScan?.message = pass.unreadablePage ? "Some captured pages could not be added." : scannerStatus
        }
        if case .completed = outcome, !pass.oneSided {
            startBlankCheck(captured)
        }
    }

    func applyDuplex() {
        guard scanPass == nil, !busy, !choosingFiles else { return }
        if let original = duplexOrder.restore() {
            invalidatePDFPreview()
            let byID = Dictionary(uniqueKeysWithValues: pages.map { ($0.id, $0) })
            pages = original.compactMap { byID[$0.id] }
            message = "Restored scan order."
            return
        }
        if let error = pairDuplex() { errorMessage = error }
    }

    private func pairDuplex(reviewBlanks: Bool = true) -> String? {
        guard let pairing = duplexOrder.pairing(in: pages) else { return "There are no two compatible one-sided passes to pair." }
        let backs = Array(pages.suffix(pairing.backCount))
        guard let reordered = duplexOrder.interleave(pages) else {
            return "The two passes have \(pairing.frontCount) front pages and \(pairing.backCount) back pages. Scan the same number on both passes, including blank backs."
        }
        invalidatePDFPreview()
        pages = reordered
        message = "Paired \(pairing.frontCount) \(pairing.frontCount == 1 ? "sheet" : "sheets") in front/back order."
        let remembered = blanksToReviewAfterPairing
        blanksToReviewAfterPairing = []
        if reviewBlanks {
            let backIDs = Set(backs.map(\.id))
            let reviewIDs = backIDs.union(remembered.map(\.id))
            let candidates = pages.filter { reviewIDs.contains($0.id) }
            startBlankCheck(candidates, previouslyMarked: remembered)
        }
        return nil
    }

    func importFiles() async {
        guard workspace != nil, !busy, !choosingFiles, scanPass == nil else { return }
        choosingFiles = true
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.pdf, .image]
        picker.allowsMultipleSelection = true
        picker.canChooseDirectories = false
        let response = picker.runModal()
        choosingFiles = false
        guard response == .OK else { return }
        await importFiles(picker.urls)
    }

    func importFiles(
        _ urls: [URL],
        load: @escaping @Sendable ([URL], URL) throws -> DocumentImport.Result = { try DocumentImport.load($0, into: $1) }
    ) async {
        guard !urls.isEmpty else { return }
        await importDocuments { try load(urls, $0) }
    }

    func prepareCameraImport() -> ContinuityCameraImport.Receive? {
        guard canReceiveImport else { return nil }
        let session = importSession
        return { [weak self] inputs in
            guard let self, self.importSession == session, self.canReceiveImport,
                  self.inlineMarkup == nil, !inputs.isEmpty else { return false }
            Task {
                guard self.importSession == session, self.inlineMarkup == nil else { return }
                await self.importDocuments { try DocumentImport.load(inputs, into: $0) }
            }
            return true
        }
    }

    private var canReceiveImport: Bool { workspace != nil && !busy && !choosingFiles && scanPass == nil }

    private func importDocuments(_ load: @escaping @Sendable (URL) throws -> DocumentImport.Result) async {
        guard let workspace, canReceiveImport else { return }
        importing = true
        message = "Importing files…"
        defer { importing = false }
        let worker = Task.detached(priority: .userInitiated) { try load(workspace) }
        do {
            let result = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            if !result.pages.isEmpty {
                append(result.pages)
                duplexOrder.record(result.pages, pairable: result.failures.isEmpty)
            }
            message = "\(result.pages.count) pages imported."
            if !result.failures.isEmpty { errorMessage = result.failures.joined(separator: "\n") }
        } catch is CancellationError {
            message = "Import cancelled."
        } catch {
            message = "Import failed."
            errorMessage = error.localizedDescription
        }
    }

    func addScan(_ url: URL, dpi: Int) {
        guard let workspace, scanPass != nil else { return }
        guard url.isFileURL else { scanPass?.unreadablePage = true; return }
        do {
            let file: URL
            if owns(url) {
                file = url
            } else {
                file = workspace.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
                try FileManager.default.copyItem(at: url, to: file)
            }
            append(try DocumentPage.pages(at: file, name: "Scan \(pages.count + 1)", scannerDPI: dpi))
            message = ""
        } catch {
            scanPass?.unreadablePage = true
            errorMessage = error.localizedDescription
        }
    }

    private func owns(_ file: URL) -> Bool {
        guard let workspace else { return false }
        let parent = workspace.resolvingSymlinksInPath().standardizedFileURL.path
        let child = file.resolvingSymlinksInPath().standardizedFileURL.path
        return child.hasPrefix(parent + "/")
    }

    private func append(_ added: [DocumentPage]) {
        invalidatePDFPreview()
        if documentDate == nil, !added.isEmpty { documentDate = .now }
        pages.append(contentsOf: added)
        if selectedPageIDs.count <= 1, let first = added.first { selection = first.id }
    }

    func moveSelection(by offset: Int) {
        guard scanPass == nil, !busy, selectedPageIDs.count == 1,
              let index = selectedIndex, pages.indices.contains(index + offset) else { return }
        invalidatePDFPreview()
        duplexOrder.invalidateUndo()
        pages.swapAt(index, index + offset)
    }

    func rotateSelection(clockwise: Bool) {
        let changes = pages.filter { selectedPageIDs.contains($0.id) }.map { page in
            var edits = page.adjustments
            edits.rotate(clockwise: clockwise)
            return (page.id, edits)
        }
        applyPageEdits(Dictionary(uniqueKeysWithValues: changes))
    }

    func restoreSelectedPages() {
        applyPageEdits(Dictionary(uniqueKeysWithValues: selectedPageIDs.map { ($0, PageAdjustments()) }))
    }

    func undoPageEdit() {
        replaceEditedPages(previousPageEdit, recordingUndo: false)
    }

    @discardableResult
    func editPage(_ original: DocumentPage.Version, adjustments: PageAdjustments) -> Bool {
        guard !busy, !choosingFiles, scanPass == nil,
              let page = pages.first(where: { $0.version == original }) else { return false }
        replaceEditedPages([page.id: page.adjusted(adjustments)])
        return true
    }

    @discardableResult
    func editPageMarkup(_ original: DocumentPage.Version, markup: [PageMarkup]) -> Bool {
        guard !busy, !choosingFiles, scanPass == nil,
              var page = pages.first(where: { $0.version == original }) else { return false }
        page.markup = markup.filter { !$0.content.isEmpty }
        replaceEditedPages([page.id: page])
        return true
    }

    private func applyPageEdits(_ changes: [UUID: PageAdjustments]) {
        let edited = pages.compactMap { page in changes[page.id].map { page.adjusted($0) } }
        replaceEditedPages(Dictionary(uniqueKeysWithValues: edited.map { ($0.id, $0) }))
    }

    private func replaceEditedPages(_ changes: [UUID: DocumentPage], recordingUndo: Bool = true) {
        guard scanPass == nil, !busy, !choosingFiles else { return }
        var previous: [UUID: DocumentPage] = [:]
        let updated = pages.map { page in
            guard let edited = changes[page.id], edited.version != page.version else { return page }
            previous[page.id] = page
            return edited
        }
        guard !previous.isEmpty else { return }
        invalidatePDFPreview()
        pages = updated
        previousPageEdit = recordingUndo ? previous : [:]
        message = recordingUndo ? "Page edits applied." : "Last page edit undone."
    }

    func findBlankPages() {
        startBlankCheck(pages, previouslyMarked: blanksToReviewAfterPairing)
    }

    private func startBlankCheck(_ candidates: [DocumentPage], previouslyMarked: Set<DocumentPage.Version> = []) {
        guard !candidates.isEmpty, !busy, !choosingFiles, scanPass == nil else { return }
        checkingBlankPages = true
        blankReview = nil
        let worker = Task.detached(priority: .utility) {
            var blanks: [DocumentPage.Version] = []
            var unreadable = 0
            for page in candidates {
                do {
                    if try PageAnalysis.isLikelyBlank(page) { blanks.append(page.version) }
                } catch {
                    unreadable += 1
                }
            }
            return (blanks, unreadable)
        }
        Task {
            let (blanks, unreadable) = await worker.value
            checkingBlankPages = false
            let skipped = unreadable == 0 ? "" : " Could not check \(unreadable) \(unreadable == 1 ? "page" : "pages")."
            if blanks.isEmpty {
                message = unreadable == candidates.count
                    ? skipped.trimmingCharacters(in: .whitespaces) : "No likely blank pages." + skipped
                return
            }
            let blankVersions = Set(blanks)
            let items = pages.enumerated().compactMap { index, page in
                blankVersions.contains(page.version) ? BlankPageReview.Item(page: page, number: index + 1) : nil
            }
            let pending = duplexOrder.pendingPageIDs(in: pages)
            let pairing = duplexOrder.pairing(in: pages)
            blankReview = BlankPageReview(
                items: items,
                skipped: unreadable,
                pendingDuplexIDs: pending.intersection(items.map(\.id)),
                canPairDuplex: pairing.map { $0.frontCount == $0.backCount } ?? false,
                initiallyMarked: Set(items.filter { previouslyMarked.contains($0.page.version) }.map(\.id))
            )
            message = "Review \(items.count) likely blank \(items.count == 1 ? "page" : "pages")." + skipped
        }
    }

    func dismissBlankReview() {
        guard let review = blankReview else { return }
        let reviewedIDs = Set(review.items.map(\.id))
        blanksToReviewAfterPairing = blanksToReviewAfterPairing.filter { !reviewedIDs.contains($0.id) }
        blankReview = nil
        message = "Kept all pages."
    }

    func applyBlankReview(_ ids: Set<UUID>, action: BlankPageReview.Action = .remove) {
        guard scanPass == nil, !busy, !choosingFiles, let review = blankReview else { return }
        let items = review.items.filter { ids.contains($0.id) }
        let approved = Set(items.map(\.id))
        guard !approved.isEmpty else { return }
        let pending = duplexOrder.pendingPageIDs(in: pages)
        let affectsDuplex = !pending.isDisjoint(with: approved)

        switch action {
        case .remove:
            guard !affectsDuplex else { return }
        case .pairAndRemove:
            guard affectsDuplex else { return }
            if let error = pairDuplex(reviewBlanks: false) {
                errorMessage = error
                return
            }
        case .reviewAfterPairing:
            guard affectsDuplex else { return }
            let reviewedIDs = Set(review.items.map(\.id))
            blanksToReviewAfterPairing = blanksToReviewAfterPairing.filter { !reviewedIDs.contains($0.id) }
            blanksToReviewAfterPairing.formUnion(items.map { $0.page.version })
            blankReview = nil
            message = "Blank pages kept for review after duplex pairing."
            return
        case .removeWithoutPairing:
            guard affectsDuplex else { return }
            duplexOrder.abandonPendingPairing(for: pending)
        }

        removePages(approved)
        let count = approved.count
        message = action == .pairAndRemove
            ? "Duplex paired. Removed \(count) \(count == 1 ? "page" : "pages")."
            : "Removed \(count) \(count == 1 ? "page" : "pages")."
    }

    func removeSelection() {
        guard scanPass == nil, !busy, !choosingFiles, selectedPageIDs.count == 1 else { return }
        removePages(selectedPageIDs)
    }

    private func removePages(_ ids: Set<UUID>) {
        let removed = pages.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        let fallbackIndex = selectedIndex ?? 0
        let retainedIDs = selectedPageIDs.subtracting(ids)
        let retainedPrimary = selection.flatMap { ids.contains($0) ? nil : $0 }
        invalidatePDFPreview()
        duplexOrder.invalidateUndo()
        pages.removeAll { ids.contains($0.id) }
        blanksToReviewAfterPairing = blanksToReviewAfterPairing.filter { !ids.contains($0.id) }
        previousPageEdit = previousPageEdit.filter { !ids.contains($0.key) }
        let retainedSources = Set(pages.map(\.file))
        for file in Set(removed.map(\.file)).subtracting(retainedSources) where owns(file) {
            try? FileManager.default.removeItem(at: file)
        }
        if retainedIDs.isEmpty {
            selection = pages.isEmpty ? nil : pages[min(fallbackIndex, pages.count - 1)].id
        } else {
            selectPages(retainedIDs, primary: retainedPrimary)
        }
    }

    private func invalidatePDFPreview(documentChanged: Bool = true) {
        if documentChanged {
            discardPDFNameSuggestion()
            redactionReview = nil
            mcpRedaction = nil
            cachedText = nil
            ocrKey = nil
            mcpOCR = nil
            blankReview = nil
        }
        if let cachedPDF { try? FileManager.default.removeItem(at: cachedPDF.url) }
        cachedPDF = nil
        if pdfPreviewURL != nil { pdfPreviewURL = nil }
        removeDraftPreview()
    }

    private func removeDraftPreview() {
        if let draftPreviewURL { try? FileManager.default.removeItem(at: draftPreviewURL) }
        draftPreviewURL = nil
    }

    func beginExportSetup(searchable: Bool, selectionOnly: Bool = false) -> PDFExportDraft? {
        let selection = selectionOnly ? selectedPageIDs : nil
        let queuedPages = pagesForExport(selection)
        guard !queuedPages.isEmpty, !busy, !choosingFiles, scanPass == nil, redactionReview == nil else { return nil }
        let redacted = queuedPages.contains(where: \.hasRedactions)
        let hasFlattenableMarkup = !redacted && queuedPages.contains { page in
            page.markup.contains { mark in
                if case .note = mark.content { return false }
                return true
            }
        }
        choosingFiles = true
        return PDFExportDraft(
            pages: queuedPages.map(\.version), selection: selection, date: filenameDate, name: pdfNaming.title,
            lastFilename: selection == nil && !hasUnexportedPages ? lastExport?.filename : nil,
            redacted: redacted, hasFlattenableMarkup: hasFlattenableMarkup,
            settings: .init(naming: pdfNaming.options, compression: preferredCompression, searchable: searchable)
        )
    }

    func endExportSetup() { choosingFiles = false }

    func saveExport(_ draft: PDFExportDraft, settings: PDFExportSettings, filename: String, indra: URL?) async {
        guard pagesForExport(draft.selection).map(\.version) == draft.pages else {
            errorMessage = "The pages changed while you were setting up the export. Open Export again to review the current pages."
            return
        }
        guard redactionReview == nil else {
            errorMessage = "Review the pending redactions before exporting."
            return
        }
        guard canPreparePDF(searchable: settings.searchable, indra: indra) else { return }
        let parentWindow = NSApp.keyWindow ?? NSApp.mainWindow
        let picker = NSSavePanel()
        picker.allowedContentTypes = [.pdf]
        picker.title = draft.title
        picker.nameFieldStringValue = filename

        choosingFiles = true
        let response: NSApplication.ModalResponse
        if let parentWindow {
            response = await picker.beginSheetModal(for: parentWindow)
        } else {
            response = picker.runModal()
        }
        choosingFiles = false
        guard response == .OK, let destination = picker.url else { return }
        defaults.set(settings.compression.rawValue, forKey: Self.compressionPreference)
        await exportPDF(to: destination, searchable: settings.searchable, indra: indra,
                        compression: settings.compression, flattenMarkup: !draft.hasFlattenableMarkup || settings.flattenMarkup,
                        selectedPageIDs: draft.selection)
    }

    private func pagesForExport(_ selection: Set<UUID>?) -> [DocumentPage] {
        selection.map { ids in pages.filter { ids.contains($0.id) } } ?? pages
    }

    @discardableResult
    func exportPDF(to destination: URL, searchable: Bool, indra: URL?, compression: PDFExport.Compression,
                   flattenMarkup: Bool = true, selectedPageIDs: Set<UUID>? = nil) async -> PDFExport.Result? {
        guard canPreparePDF(searchable: searchable, indra: indra) else { return nil }
        let queuedPages = pagesForExport(selectedPageIDs)
        guard !queuedPages.isEmpty, selectedPageIDs.map({ queuedPages.count == $0.count }) ?? true else { return nil }
        let operation: PDFOperation = selectedPageIDs == nil ? .export : .selectionExport
        return await preparePDF(queuedPages, to: destination, indra: searchable ? indra : nil,
                                compression: compression, flattenMarkup: flattenMarkup, operation: operation)
    }

    func prepareSharedPDF(searchable: Bool, indra: URL?) async -> URL? {
        guard let workspace, canPreparePDF(searchable: searchable, indra: indra) else { return nil }
        let directory = workspace.appendingPathComponent("Share-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }

        let destination = directory.appendingPathComponent(pdfFilename)
        guard let result = await preparePDF(
            pages, to: destination, indra: searchable ? indra : nil, compression: preferredCompression, operation: .share
        ) else {
            try? FileManager.default.removeItem(at: directory)
            return nil
        }

        if result.ocrPages > 0, result.recognizedLines == 0 {
            message = "Indra found no text in the PDF."
        }
        sharedDirectories.insert(directory.standardizedFileURL.path)
        // Keep the attachment available to the service even if the page queue changes.
        return destination
    }

    private func canPreparePDF(searchable: Bool, indra: URL?) -> Bool {
        guard !pages.isEmpty, !busy, !choosingFiles, scanPass == nil, redactionReview == nil else { return false }
        if searchable, indra == nil {
            errorMessage = ScanDeskError.indraUnavailable.localizedDescription
            return false
        }
        return true
    }

    private func preparePDF(
        _ queuedPages: [DocumentPage], to destination: URL, indra: URL?,
        compression: PDFExport.Compression, flattenMarkup: Bool = true, operation: PDFOperation
    ) async -> PDFExport.Result? {
        guard let workspace else { pdfOperation = nil; return nil }
        let selectionOnly = operation == .selectionExport
        let key = PDFCacheKey(pages: queuedPages.map(\.version), indra: indra,
                              compression: compression, flattenMarkup: flattenMarkup)
        let reusable: PreparedPDF?
        if let cachedPDF, cachedPDF.key == key, FileManager.default.fileExists(atPath: cachedPDF.url.path) {
            reusable = cachedPDF
        } else {
            if !selectionOnly { invalidatePDFPreview(documentChanged: false) }
            reusable = nil
        }
        let cacheURL = reusable?.url ?? workspace.appendingPathComponent("Prepared-\(UUID().uuidString).pdf")
        let preview = !selectionOnly && indra != nil && reusable == nil
            ? workspace.appendingPathComponent("Preview-\(UUID().uuidString).pdf") : nil
        pdfOperation = operation
        cancellingPDF = false
        if reusable != nil {
            exportProgress = .savingPDF
        } else if preview != nil {
            exportProgress = .preparingPreview
        } else if indra != nil {
            exportProgress = .preparingOCR
        } else {
            exportProgress = compression == .none ? .savingPDF : .compressingPDF
        }
        message = ""
        defer {
            if selectionOnly, reusable == nil { try? FileManager.default.removeItem(at: cacheURL) }
            exportWorker = nil
            pdfOperation = nil
            exportProgress = nil
            cancellingPDF = false
        }
        let (updates, reporter) = AsyncStream<PDFExport.Progress>.makeStream()
        let worker = Task.detached(priority: .userInitiated) {
            defer { reporter.finish() }
            do {
                let prepared: PreparedPDF
                if let reusable {
                    prepared = reusable
                } else {
                    let result = try PDFExport.write(
                        pages: queuedPages, to: cacheURL, indra: indra,
                        compression: compression, flattenMarkup: flattenMarkup, previewAt: preview
                    ) { reporter.yield($0) }
                    prepared = PreparedPDF(key: key, url: cacheURL, result: result)
                }
                reporter.yield(.savingPDF)
                try PDFExport.publish(from: prepared.url, to: destination, overwrite: operation != .mcpExport)
                return prepared
            } catch {
                if reusable == nil { try? FileManager.default.removeItem(at: cacheURL) }
                throw error
            }
        }
        exportWorker = worker
        do {
            let prepared = try await withTaskCancellationHandler {
                for await progress in updates {
                    if case .previewReady(let url) = progress {
                        draftPreviewURL = url
                        pdfPreviewURL = url
                    } else {
                        exportProgress = progress
                    }
                }
                return try await worker.value
            } onCancel: { worker.cancel() }
            let result = prepared.result
            if selectionOnly {
                let count = queuedPages.count
                let size = ByteCountFormatter.string(fromByteCount: result.fileSize, countStyle: .file)
                message = "Saved \(count) selected \(count == 1 ? "page" : "pages") to \(destination.lastPathComponent) (\(size))."
                if result.ocrPages > 0, result.recognizedLines == 0 { message += " Indra found no text." }
                return result
            }
            cachedPDF = prepared
            if let text = result.textPages {
                let textKey = OCRCacheKey(pages: queuedPages.map(\.version), indra: indra)
                if ocrKey != textKey { mcpOCR = nil }
                ocrKey = textKey
                cachedText = text
            }
            if pdfPreviewURL != prepared.url { pdfPreviewURL = prepared.url }
            removeDraftPreview()
            if operation != .share {
                lastExport = (queuedPages.map(\.version), destination.lastPathComponent, result.fileSize)
                let size = ByteCountFormatter.string(fromByteCount: result.fileSize, countStyle: .file)
                if result.ocrPages > 0, result.recognizedLines == 0 {
                    message = "PDF saved (\(size)). Indra found no text."
                } else {
                    message = "Saved \(destination.lastPathComponent) (\(size))."
                }
            }
            if operation == .mcpExport {
                mcpExport?.state = .completed
                mcpExport?.message = message
                mcpExport?.path = destination.path
            }
            return result
        } catch {
            if let preview, draftPreviewURL == nil { try? FileManager.default.removeItem(at: preview) }
            let cancelled = error is CancellationError
            message = cancelled ? "PDF preparation cancelled." : (operation == .share ? "Could not prepare the PDF to share." : "Export failed.")
            if operation == .mcpExport {
                mcpExport?.state = cancelled ? .cancelled : .failed
                mcpExport?.message = cancelled ? message : error.localizedDescription
            } else if !cancelled {
                errorMessage = error.localizedDescription
            }
            return nil
        }
    }

    func cancelPDF() {
        guard exportWorker != nil || ocrWorker != nil else { return }
        cancellingPDF = true
        exportWorker?.cancel()
        ocrWorker?.cancel()
        if recognizingText { mcpOCR?.state = .cancelling }
    }

    func handleMCP(_ request: ScanRequest, scanner: ScannerController, indra: URL?, exportFolder: String) -> ScanReply {
        if request.command == .status {
            let pairing = duplexOrder.pairing(in: pages)
            return ScanReply(status: ScanStatus(
                scanners: scanner.devices.map(\.name),
                selectedScanner: scanner.devices.first(where: { $0.id == scanner.selectedID })?.name,
                scannerStatus: scanner.status, scannerBusy: scanner.isBusy,
                paperSource: scanner.source.rawValue, requestedDPI: scanner.dpi, automaticDuplex: scanner.automaticDuplex,
                pageCount: pages.count, canPairDuplex: pairing.map { $0.frontCount == $0.backCount } ?? false,
                exporting: exporting, importing: importing, exportFolderConfigured: !exportFolder.isEmpty,
                ocrAvailable: indra != nil, scanJob: mcpScan, exportJob: mcpExport, ocrJob: mcpOCR,
                checkingBlankPages: checkingBlankPages, blankPagesForReview: blankReview?.items.count ?? 0
            ))
        }
        guard inlineMarkup == nil else {
            return ScanReply(error: "Finish Markup in the Scan Desk window before using this tool.")
        }
        if request.command == .getOCRText {
            return getMCPText(request, scanner: scanner, indra: indra)
        }
        if request.command == .suggestRedactions, request.redactionTargets == nil {
            guard let job = mcpRedaction, request.jobID == job.id else {
                return ScanReply(error: "That redaction search is no longer available.")
            }
            return ScanReply(job: job)
        }
        if request.command == .cancelScan {
            guard let id = request.jobID, scanPass?.jobID == id, scanner.canCancel else {
                return ScanReply(error: "That MCP scan job is no longer cancellable. Check status.")
            }
            cancelScan(using: scanner)
            return ScanReply(job: mcpScan)
        }
        guard !busy, !choosingFiles, !scanner.isBusy, scanPass == nil else {
            return ScanReply(error: "Scan Desk is busy. Check status before trying again.")
        }
        switch request.command {
        case .startScan:
            guard scanner.selectedID != nil else { return ScanReply(error: "Select a scanner in Scan Desk.") }
            let job = ScanJob()
            guard startScan(using: scanner, job: job) else { return ScanReply(error: scanner.status) }
            return ScanReply(job: job)
        case .pairDuplex:
            if let error = pairDuplex() { return ScanReply(error: error) }
            return ScanReply(message: message)
        case .exportPDF:
            return startMCPExport(request, indra: indra, folder: exportFolder)
        case .suggestPDFName:
            return suggestPDFName(request)
        case .suggestRedactions:
            return startRedactionSearch(request)
        case .status, .cancelScan, .getOCRText:
            return ScanReply(error: "Unexpected Scan Desk command.")
        }
    }

    private func getMCPText(_ request: ScanRequest, scanner: ScannerController, indra: URL?) -> ScanReply {
        let key = OCRCacheKey(pages: pages.map(\.version), indra: indra)
        if !recognizingText, ocrKey != key { cachedText = nil; mcpOCR = nil; ocrKey = nil }
        if let id = request.jobID, id != mcpOCR?.id {
            return ScanReply(error: "That OCR job is no longer available. Request text again without jobID.")
        }
        let page = request.page ?? 1
        let offset = request.offset ?? 0
        guard page > 0, page <= pages.count, offset >= 0 else {
            return ScanReply(error: "Choose a page in the current document and a nonnegative offset.")
        }
        if recognizingText { return ScanReply(job: mcpOCR) }
        if let cachedText {
            if mcpOCR == nil { mcpOCR = ScanJob(state: .completed) }
            guard let job = mcpOCR,
                  let chunk = OCRTextChunk(jobID: job.id, pages: cachedText, page: page, offset: offset) else {
                return ScanReply(error: "The offset is beyond the end of this page.")
            }
            return ScanReply(job: job, ocrText: chunk)
        }
        if request.jobID != nil { return ScanReply(job: mcpOCR) }
        guard !busy, !choosingFiles, !scanner.isBusy, scanPass == nil else {
            return ScanReply(error: "Scan Desk is busy. Check status before trying again.")
        }
        let queuedPages = pages
        let job = ScanJob()
        mcpOCR = job
        ocrKey = key
        recognizingText = true
        cancellingPDF = false
        exportProgress = .preparingOCR
        let (updates, reporter) = AsyncStream<PDFExport.Progress>.makeStream()
        let worker = Task.detached(priority: .userInitiated) {
            defer { reporter.finish() }
            return try PDFExport.recognizeText(pages: queuedPages, indra: indra) { reporter.yield($0) }.textPages
        }
        ocrWorker = worker
        Task {
            defer { recognizingText = false; ocrWorker = nil; exportProgress = nil; cancellingPDF = false }
            do {
                for await progress in updates { exportProgress = progress }
                let text = try await worker.value
                guard !worker.isCancelled else { throw CancellationError() }
                cachedText = text
                mcpOCR?.state = .completed
                mcpOCR?.message = "Text ready for \(text.count) pages."
                message = mcpOCR?.message ?? ""
            } catch {
                mcpOCR?.state = error is CancellationError ? .cancelled : .failed
                mcpOCR?.message = error is CancellationError ? "Text recognition cancelled." : error.localizedDescription
                message = mcpOCR?.message ?? ""
            }
        }
        return ScanReply(job: job)
    }

    private func suggestPDFName(_ request: ScanRequest) -> ScanReply {
        guard let job = mcpOCR, job.id == request.jobID, job.state == .completed,
              let source = ocrKey, source.pages == pages.map(\.version) else {
            return ScanReply(error: "Use a completed get_ocr_text jobID for the current document. Request text again if the pages changed.")
        }
        guard let suppliedName = request.filename, let title = ScanFilename.suggestedTitle(suppliedName) else {
            return ScanReply(error: "Provide a short, visible document name without directory components.")
        }
        let clientName = MCPClientIdentity(name: request.client?.name ?? "").name
        let suggestion = PDFNameSuggestion(title: title, clientName: clientName, pages: source.pages)
        if pdfNameSuggestion != suggestion { pdfNameSuggestion = suggestion }
        return ScanReply(message: "Suggestion ready for review in Scan Desk’s Rename popup. The user can edit it and click Apply before exporting.")
    }

    private func startRedactionSearch(_ request: ScanRequest) -> ScanReply {
        guard redactionReview == nil else {
            return ScanReply(error: "Review or cancel the current redaction suggestions in Scan Desk first.")
        }
        guard let job = mcpOCR, request.jobID == job.id, job.state == .completed,
              ocrKey?.pages == pages.map(\.version) else {
            return ScanReply(error: "Provide a completed get_ocr_text jobID for the current pages.")
        }
        guard let targets = request.redactionTargets, (1...30).contains(targets.count), targets.allSatisfy({ target in
            target.page > 0 && target.page <= pages.count && (1...240).contains(target.text.utf8.count)
                && !target.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && target.text.rangeOfCharacter(from: .controlCharacters) == nil
        }) else { return ScanReply(error: "Choose current page numbers and short phrases from individual lines.") }

        let queuedPages = pages
        let clientName = MCPClientIdentity(name: request.client?.name ?? "").name
        let search = ScanJob()
        mcpRedaction = search
        findingRedactions = true
        let worker = Task.detached(priority: .userInitiated) {
            try RedactionReview.locate(targets, in: queuedPages, clientName: clientName)
        }
        redactionWorker = worker
        Task {
            defer { findingRedactions = false; redactionWorker = nil }
            do {
                let review = try await worker.value
                guard !worker.isCancelled else { throw CancellationError() }
                if !review.items.isEmpty { redactionReview = review }
                let count = review.items.count
                let result = count == 0 ? "No matching text found. Use Markup → Redact to mark areas manually."
                    : "Found \(count) \(count == 1 ? "line" : "lines") for review in Scan Desk."
                let missing = review.unmatched.count
                let unmatched = missing == 0 ? "" : " Could not locate \(missing) suggested \(missing == 1 ? "phrase" : "phrases")."
                message = result + unmatched
                mcpRedaction?.state = .completed
                mcpRedaction?.message = message
            } catch {
                let cancelled = worker.isCancelled
                message = cancelled ? "Redaction search cancelled." : error.localizedDescription
                mcpRedaction?.state = cancelled ? .cancelled : .failed
                mcpRedaction?.message = message
            }
        }
        return ScanReply(job: search)
    }

    func cancelRedactionSearch() {
        mcpRedaction?.state = .cancelling
        redactionWorker?.cancel()
    }

    func dismissRedactionReview() {
        guard redactionReview != nil else { return }
        redactionReview = nil
        message = "Redaction suggestions dismissed."
        mcpRedaction?.message = message
    }

    func applyRedactionReview(_ ids: Set<UUID>) {
        guard !busy, !choosingFiles, scanPass == nil, inlineMarkup == nil, let review = redactionReview else { return }
        let selected = review.items.filter { ids.contains($0.id) }
        let byPage = Dictionary(grouping: selected) { $0.page.version }
        guard !byPage.isEmpty, Set(pages.map(\.version)).isSuperset(of: byPage.keys) else { return }
        let changed = pages.compactMap { page -> DocumentPage? in
            guard let items = byPage[page.version] else { return nil }
            var edited = page
            edited.markup.append(contentsOf: items.map(\.mark))
            return edited
        }
        let completed = mcpRedaction
        replaceEditedPages(Dictionary(uniqueKeysWithValues: changed.map { ($0.id, $0) }))
        mcpRedaction = completed
        message = "Added \(selected.count) \(selected.count == 1 ? "redaction" : "redactions"). Export a redacted copy when ready."
        mcpRedaction?.message = message
    }

    private func startMCPExport(_ request: ScanRequest, indra: URL?, folder: String) -> ScanReply {
        guard redactionReview == nil else { return ScanReply(error: "Review the pending redactions in Scan Desk before exporting.") }
        guard !pages.isEmpty else { return ScanReply(error: "There are no pages to export.") }
        var isDirectory: ObjCBool = false
        guard !folder.isEmpty, FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return ScanReply(error: "Choose an export folder under MCP → Setup in Scan Desk.")
        }
        guard let name = request.filename, name.utf8.count <= 255,
              name.count > 4, name.lowercased().hasSuffix(".pdf"), !name.hasPrefix("."),
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil else {
            return ScanReply(error: "Use a visible filename ending in .pdf with no directory components.")
        }
        let searchable = request.searchable ?? true
        if searchable, indra == nil { return ScanReply(error: ScanDeskError.indraUnavailable.localizedDescription) }
        let destination = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(name, isDirectory: false)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            return ScanReply(error: "A file with that name already exists in the export folder.")
        }
        let job = ScanJob()
        guard let compression = PDFExport.Compression(rawValue: request.compression ?? "balanced") else {
            return ScanReply(error: "Compression must be none, light, balanced or strong.")
        }
        mcpExport = job
        pdfOperation = .mcpExport
        Task {
            _ = await preparePDF(
                pages, to: destination, indra: searchable ? indra : nil, compression: compression,
                flattenMarkup: request.flattenMarkup ?? true, operation: .mcpExport
            )
        }
        return ScanReply(job: job)
    }
}

private struct WorkspaceView: View {
    @ObservedObject var scanner: ScannerController
    @ObservedObject var document: ScanDocument
    @ObservedObject var signatures: SavedSignatureStore
    @StateObject private var exportPresets = PDFExportPresets()
    @StateObject private var cameraImport = ContinuityCameraImport()
    let localMCP: LocalMCP
    let indra: URL?
    @AppStorage("searchableExport") private var searchable = true
    @State private var confirmNewDocument = false
    @State private var showingScanSetup = false
    @State private var showingDocumentInfo = false
    @State private var showingRedactionReview = false
    @State private var editingPDFName = false
    @State private var editingPage: DocumentPage?
    @State private var targetingEmptyWorkspace = false
    @State private var exportDraft: PDFExportDraft?
    @State private var pendingExport: (draft: PDFExportDraft, settings: PDFExportSettings, filename: String)?
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color { ScanDeskStyle.accent(colorScheme) }
    private var canvasColor: NSColor { ScanDeskStyle.canvas(colorScheme) }
    private var controlsLocked: Bool { document.busy || scanner.isBusy }
    private var showingWorkspaceDialog: Bool {
        exportDraft != nil || pendingExport != nil || editingPage != nil || document.blankReview != nil
            || showingRedactionReview || confirmNewDocument || document.errorMessage != nil
    }
    private var canResetDocument: Bool { !document.pages.isEmpty || !document.pdfNaming.title.isEmpty }
    private var canImportFiles: Bool { document.workspace != nil && !controlsLocked && !showingWorkspaceDialog }
    private var canScan: Bool { scanner.selectedID != nil && canImportFiles }
    private var canStartNewDocument: Bool { canResetDocument && canImportFiles }
    private var canRenamePDF: Bool { !document.busy && !showingWorkspaceDialog }
    private var canOutputPDF: Bool {
        !document.pages.isEmpty && !controlsLocked && !showingWorkspaceDialog && document.redactionReview == nil
    }
    private var hasSingleSelection: Bool { document.selectedPageIDs.count == 1 }
    private var awaitingScannedPage: Bool { scanner.isBusy && scanner.canCancel && !scanner.isCheckingDuplex }

    var body: some View {
        HStack(spacing: 0) {
            pagesSidebar
                .frame(width: 198)
            Divider()
            VStack(spacing: 0) {
                preview
                Divider()
                statusBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ScanDeskStyle.window)
        .tint(accent)
        .focusedSceneValue(\.workspaceFileActions, WorkspaceFileActions(
            newDocument: canStartNewDocument ? startNewDocument : nil,
            importFiles: canImportFiles ? importFiles : nil,
            renamePDF: canRenamePDF ? showRename : nil,
            savePDF: canOutputPDF ? { showExportSetup() } : nil
        ))
        .toolbar { workspaceToolbar }
        .safeAreaInset(edge: .top, spacing: 0) { legacyToolbar }
        .sheet(item: $editingPage) { page in
            PageEditor(page: page) { edits in
                if document.editPage(page.version, adjustments: edits) { editingPage = nil }
            } cancel: {
                editingPage = nil
            }
        }
        .sheet(item: $exportDraft, onDismiss: finishExportSetup) { draft in
            PDFExportSheet(draft: draft, presets: exportPresets, hasOCREngine: indra != nil, continueToSave: { settings, filename in
                pendingExport = (draft, settings, filename)
                exportDraft = nil
            }, cancel: {
                exportDraft = nil
            }, settings: draft.settings)
        }
        .onDisappear {
            if exportDraft != nil { document.endExportSetup() }
            document.finishMarkup()
        }
        .sheet(item: Binding(get: { document.blankReview }, set: { if $0 == nil { document.dismissBlankReview() } })) { review in
            BlankPageReviewSheet(review: review, apply: document.applyBlankReview, close: document.dismissBlankReview)
        }
        .sheet(item: Binding(get: { showingRedactionReview ? document.redactionReview : nil }, set: { review in
            if review == nil { document.dismissRedactionReview(); showingRedactionReview = false }
        })) { review in
            RedactionReviewSheet(review: review, apply: document.applyRedactionReview, close: document.dismissRedactionReview)
        }
        .onChange(of: document.redactionReview?.id) { _, id in
            showingRedactionReview = id != nil && editingPage == nil && document.blankReview == nil
                && document.errorMessage == nil && !confirmNewDocument && !editingPDFName
                && !showingScanSetup && !showingDocumentInfo
        }
        .onChange(of: scanner.selectedID, initial: true) { scanner.checkDuplexSupport() }
        .onChange(of: scanner.source) { scanner.checkDuplexSupport() }
        .confirmationDialog("Start a new document?", isPresented: $confirmNewDocument, titleVisibility: .visible) {
            Button("Discard Pages", role: .destructive) { document.newDocument() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The current scan queue contains pages or edits you haven’t exported.")
        }
        .alert("Scan Desk", isPresented: Binding(
            get: { document.errorMessage != nil },
            set: { if !$0 { document.errorMessage = nil } }
        )) {
            Button("OK") { document.errorMessage = nil }
        } message: {
            Text(document.errorMessage ?? "")
        }
    }

    private func startNewDocument() {
        guard canStartNewDocument, document.finishMarkup() else { return }
        if document.hasUnexportedPages {
            confirmNewDocument = true
        } else {
            document.newDocument()
        }
    }

    private func importFiles() {
        guard canImportFiles, document.finishMarkup() else { return }
        Task { await document.importFiles() }
    }

    private func startScan() {
        if document.finishMarkup() { document.startScan(using: scanner) }
    }

    private func cameraButton(isWorkspaceRow: Bool = false) -> some View {
        ContinuityCameraButton(importer: cameraImport, isWorkspaceRow: isWorkspaceRow) {
            guard canImportFiles, document.finishMarkup() else { return nil }
            return document.prepareCameraImport()
        }
        .accessibilityLabel("Import from iPhone or iPad")
        .disabled(!canImportFiles)
    }

    private func showRename() {
        if canRenamePDF { editingPDFName = true }
    }

    private func showExportSetup(selectionOnly: Bool = false) {
        guard exportDraft == nil, pendingExport == nil, document.finishMarkup() else { return }
        exportDraft = document.beginExportSetup(searchable: searchable, selectionOnly: selectionOnly)
    }

    private func finishExportSetup() {
        document.endExportSetup()
        guard let pendingExport else { return }
        self.pendingExport = nil
        Task {
            await document.saveExport(pendingExport.draft, settings: pendingExport.settings,
                                      filename: pendingExport.filename, indra: indra)
        }
    }

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        if #available(macOS 26, *) {
            ToolbarItemGroup(placement: .automatic) { captureActions }
            ToolbarSpacer(.flexible, placement: .automatic)
            ToolbarItemGroup(placement: .automatic) { outputActions }
        }
    }

    @ViewBuilder
    private var legacyToolbar: some View {
        if #unavailable(macOS 26) {
            VStack(spacing: 0) {
                HStack {
                    captureActions
                    Spacer()
                    outputActions
                }
                .padding(.horizontal, ScanDeskStyle.standard)
                .padding(.vertical, ScanDeskStyle.compact)
                Divider()
            }
            .background(ScanDeskStyle.panel)
        }
    }

    @ViewBuilder
    private var captureActions: some View {
        Button(action: importFiles) {
            ScanDeskActionLabel(title: "Import Files…", symbol: ScanDeskActionLabel.importSymbol,
                                busyTitle: document.importing ? "Importing…" : nil)
        }
        .help("Import images or PDF files")
        .disabled(!canImportFiles)

        cameraButton().fixedSize()

        if scanner.isBusy {
            Button(scanner.isCheckingDuplex ? "Cancel Check" : "Cancel Scan", systemImage: "xmark.circle") {
                document.cancelScan(using: scanner)
            }
            .disabled(!scanner.canCancel)
        } else {
            scanButton
        }
    }

    private var scanButton: some View {
        Button(action: startScan) {
            Label("Scan", systemImage: "scanner").labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canScan)
        .help("Scan using the current settings")
    }

    @ViewBuilder
    private var outputActions: some View {
        SharePDFButton(isPreparing: document.preparingShare) {
            guard document.finishMarkup() else { return nil }
            return await document.prepareSharedPDF(searchable: searchable, indra: indra)
        }
        .disabled(document.workspace == nil || !canOutputPDF)

        Button {
            showExportSetup()
        } label: {
            Label("Save PDF…", systemImage: "arrow.down.doc").labelStyle(.titleAndIcon)
        }
        .help("Save the current document as a PDF")
        .keyboardShortcut("e")
        .disabled(!canOutputPDF)
    }

    private var scanSetup: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
            Text("Scan Setup")
                .font(ScanDeskStyle.heading)
                .accessibilityAddTraits(.isHeader)
            Form {
                Picker("Device", selection: $scanner.selectedID) {
                    if scanner.devices.isEmpty { Text("No scanner found").tag(nil as ObjectIdentifier?) }
                    ForEach(scanner.devices) { device in
                        Text(device.name).tag(Optional(device.id))
                    }
                }
                Picker("Source", selection: $scanner.source) {
                    ForEach(ScanSource.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Resolution", selection: $scanner.dpi) {
                    ForEach([150, 300, 600], id: \.self) { Text("\($0) dpi").tag($0) }
                }
                Toggle("Automatic duplex", isOn: Binding(
                    get: { scanner.automaticDuplex },
                    set: { scanner.setAutomaticDuplex($0) }
                ))
                .disabled(scanner.duplexSupport != true)
            }
            .formStyle(.columns)
            .disabled(controlsLocked || scanner.devices.isEmpty)

            if scanner.duplexSupport == false {
                Text("Automatic duplex is unavailable for this paper source.")
                    .font(ScanDeskStyle.metadata)
                    .foregroundStyle(.secondary)
            } else if scanner.selectedID != nil, scanner.duplexSupport == nil, !controlsLocked {
                Button("Check Duplex Support") { scanner.checkDuplexSupport() }
            }

            Divider()
            Toggle("Searchable PDF", isOn: $searchable)
                .toggleStyle(.checkbox)
                .disabled(document.busy)
                .help("Add searchable text using Indra OCR")
            if searchable, indra == nil {
                SettingsLink { Text("Configure Indra…") }
            }

            Divider()
            Text(scanner.status)
                .font(ScanDeskStyle.metadata)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(ScanDeskStyle.standard)
        .frame(width: 350)
    }

    private var pagesSidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Pages")
                    .font(ScanDeskStyle.heading)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: ScanDeskStyle.tight)
                if awaitingScannedPage {
                    ProgressView().controlSize(.small).accessibilityLabel("Receiving pages")
                }
                if !document.pages.isEmpty {
                    Button("New Document", systemImage: "plus", action: startNewDocument)
                        .labelStyle(.iconOnly)
                        .controlSize(.small)
                        .help("Clear the current queue and start a new document")
                        .disabled(!canStartNewDocument)
                }
                pageTools
                Text(document.pages.count.formatted())
                    .font(ScanDeskStyle.metadata.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(document.pages.count) pages")
            }
            .padding(.horizontal, ScanDeskStyle.standard)
            .padding(.vertical, ScanDeskStyle.compact)

            PageSidebarList(pages: document.pages, selectedIDs: document.selectedPageIDs,
                            primaryID: document.selection, waitingForPage: awaitingScannedPage,
                            canDragPages: document.inlineMarkup == nil && document.redactionReview == nil && !document.findingRedactions,
                            onSelection: document.selectWorkspacePages) { document.errorMessage = $0 }

            Divider()
            pageActions
        }
        .background(ScanDeskStyle.panel)
    }

    private var pageTools: some View {
        Menu {
            Button("Edit Page…", systemImage: "crop.rotate") {
                if let index = document.selectedIndex { editingPage = document.pages[index] }
            }
            .disabled(!hasSingleSelection)
            Button("Rotate Left", systemImage: "rotate.left") { document.rotateSelection(clockwise: false) }
                .disabled(document.selectedPageIDs.isEmpty)
            Button("Rotate Right", systemImage: "rotate.right") { document.rotateSelection(clockwise: true) }
                .disabled(document.selectedPageIDs.isEmpty)
            Divider()
            Button("Undo Last Page Edit", systemImage: "arrow.uturn.backward") { document.undoPageEdit() }
                .disabled(!document.canUndoPageEdit)
            Button(hasSingleSelection ? "Restore Original Page" : "Restore Original Pages", systemImage: "arrow.counterclockwise") { document.restoreSelectedPages() }
                .disabled(!document.selectedPagesHaveEdits)
            Divider()
            Button("Find Blank Pages…", systemImage: "doc.viewfinder") { document.findBlankPages() }
                .disabled(document.pages.isEmpty)
            Divider()
            Button("Save Selected Pages…", systemImage: "arrow.down.doc") {
                showExportSetup(selectionOnly: true)
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(!canOutputPDF || document.selectedPageIDs.isEmpty)
        } label: {
            Label("Page Tools", systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        }
        .menuIndicator(.hidden)
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Edit, review, or save selected pages")
        .disabled(controlsLocked || document.inlineMarkup != nil)
    }

    private var pageActions: some View {
        HStack(spacing: 0) {
            Button("Move Page Earlier", systemImage: "arrow.up") { document.moveSelection(by: -1) }
                .disabled(!hasSingleSelection || (document.selectedIndex ?? 0) == 0)
                .help("Move selected page earlier")
                .frame(maxWidth: .infinity)
            Button("Move Page Later", systemImage: "arrow.down") { document.moveSelection(by: 1) }
                .disabled(!hasSingleSelection || (document.selectedIndex ?? document.pages.count) >= document.pages.count - 1)
                .help("Move selected page later")
                .frame(maxWidth: .infinity)
            Button("Remove Page", systemImage: "minus.circle") { document.removeSelection() }
                .disabled(!hasSingleSelection)
                .help("Remove selected page")
                .frame(maxWidth: .infinity)
            Button(document.canUndoDuplex ? "Undo Duplex" : "Pair Duplex Passes",
                   systemImage: document.canUndoDuplex ? "arrow.uturn.backward" : "rectangle.on.rectangle") {
                document.applyDuplex()
            }
            .disabled(!document.canApplyDuplex)
            .help(document.canUndoDuplex
                  ? "Restore the capture order"
                  : "Scan the fronts, then scan the backs with the last sheet first. Pair both passes to interleave them.")
            .frame(maxWidth: .infinity)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .disabled(controlsLocked || document.inlineMarkup != nil)
        .padding(.horizontal, ScanDeskStyle.tight)
        .padding(.vertical, ScanDeskStyle.compact)
    }

    private var documentBar: some View {
        let session = document.inlineMarkup
        return HStack(spacing: ScanDeskStyle.tight) {
            renameButton
                .fixedSize()
            Text(document.pdfFilename)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: session == nil ? .infinity : 200, alignment: .leading)
                .help(document.pdfFilename)
            if let session {
                Spacer(minLength: 0)
                WorkspaceMarkupTools(session: session, signatures: signatures)
                    .id(session.page.id)
                    .layoutPriority(1)
                Spacer(minLength: 0)
            }
            HStack(spacing: ScanDeskStyle.tight) {
                Button {
                    if session == nil { document.beginMarkup() }
                    else { document.finishMarkup() }
                } label: {
                    Label("Markup", systemImage: "pencil.tip.crop.circle").labelStyle(.titleAndIcon)
                }
                .disabled(session == nil && (!hasSingleSelection || controlsLocked))
                .help(session == nil ? "Show markup tools" : "Apply edits and close markup tools")
                .accessibilityValue(session == nil ? "Off" : "On")
                .accessibilityAddTraits(session == nil ? [] : .isSelected)
                .buttonStyle(.borderless)
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(session == nil ? .clear : accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 5))

                Button("Scan Setup", systemImage: "slider.horizontal.3") { showingScanSetup.toggle() }
                    .labelStyle(.titleAndIcon)
                    .help("Choose scanner and searchable PDF settings")
                    .popover(isPresented: $showingScanSetup, arrowEdge: .bottom) {
                        scanSetup
                    }
                Button("Info", systemImage: "info.circle") { showingDocumentInfo.toggle() }
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("Document Info")
                    .help("Show scan status, page count, and file sizes")
                    .popover(isPresented: $showingDocumentInfo, arrowEdge: .bottom) {
                        DocumentInfo(pages: document.pages, selectedCount: document.selectedPageIDs.count,
                                     exportedBytes: document.exportedByteCount, status: status,
                                     scanner: scanner.devices.first(where: { $0.id == scanner.selectedID })?.name)
                    }
            }
            .fixedSize()
        }
        .controlSize(.small)
        .padding(.horizontal, ScanDeskStyle.standard)
        .padding(.vertical, 8)
        .background(ScanDeskStyle.panel)
    }

    private var renameButton: some View {
        Button(document.pdfNameSuggestion == nil ? "Rename" : "Review Name", systemImage: "pencil") {
            editingPDFName.toggle()
        }
            .labelStyle(.titleAndIcon)
            .accessibilityLabel("Rename PDF")
            .accessibilityValue(document.pdfFilename)
            .help(document.pdfNameSuggestion == nil ? "Rename \(document.pdfFilename)" : "Review the suggested PDF name")
            .disabled(!canRenamePDF)
            .popover(isPresented: $editingPDFName, arrowEdge: .bottom) {
                let suggestion = document.pdfNameSuggestion
                let draft = suggestion.map { suggestion in
                    var naming = document.pdfNaming
                    naming.useSuggestedTitle(suggestion.title)
                    return naming
                } ?? document.pdfNaming
                PDFNameEditor(naming: draft, loadedSuggestion: suggestion, suggestion: suggestion,
                              date: document.filenameDate, pageCount: document.pages.count, redacted: document.hasRedactions) { naming, source in
                    if document.renamePDF(naming, basedOn: source) { editingPDFName = false }
                } cancel: {
                    document.discardPDFNameSuggestion()
                    editingPDFName = false
                }
                .disabled(document.busy)
            }
            .onChange(of: document.pdfNameSuggestion) { previous, current in
                guard current != nil else {
                    if previous != nil { editingPDFName = false }
                    return
                }
                if editingPage == nil, document.blankReview == nil, document.redactionReview == nil, document.errorMessage == nil,
                   !confirmNewDocument, !showingScanSetup, !showingDocumentInfo {
                    editingPDFName = true
                }
            }
    }

    private var preview: some View {
        VStack(spacing: 0) {
            documentBar
            Divider()
            if let progress = document.exportProgress {
                PDFExportBanner(progress: progress, preparingShare: document.preparingShare,
                                cancelling: document.cancellingPDF) { document.cancelPDF() }
                Divider()
            }
            ZStack {
                Color(nsColor: canvasColor)
                if let session = document.inlineMarkup {
                    WorkspaceMarkupPreview(session: session).id(session.page.id)
                } else if let url = document.pdfPreviewURL, !document.pages.isEmpty {
                    ExportPDFPreview(url: url, pageIndex: document.selectedIndex ?? 0, background: canvasColor) { index in
                        if document.pages.indices.contains(index) {
                            document.selectPreviewPage(document.pages[index].id)
                        }
                    }
                    .accessibilityLabel("PDF preview")
                } else if let index = document.selectedIndex {
                    PagePreview(page: document.pages[index]).id(document.pages[index].version)
                } else if awaitingScannedPage {
                    VStack(spacing: ScanDeskStyle.standard) {
                        PageThumbnail(page: nil)
                        Text("Waiting for the first page…").foregroundStyle(.secondary)
                    }
                } else {
                    emptyWorkspace
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyWorkspace: some View {
        let isDropTarget = targetingEmptyWorkspace && canImportFiles
        return VStack(spacing: 26) {
            VStack(spacing: ScanDeskStyle.standard) {
                WorkspacePaperMark(accent: accent)
                Text(isDropTarget ? "Release to import" : "Drop PDFs or images")
                    .font(.system(size: 30, weight: .medium))
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
            }
            emptyImportActions
        }
        .padding(ScanDeskStyle.roomy)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ScanDeskStyle.panel)
        .contentShape(Rectangle())
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(accent, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(ScanDeskStyle.standard)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .dropDestination(for: DocumentImport.DroppedFile.self) { files, _ in
            guard canImportFiles, !files.isEmpty else { return false }
            Task { await document.importFiles(files.map(\.url)) }
            return true
        } isTargeted: { targetingEmptyWorkspace = $0 }
    }

    private var emptyImportActions: some View {
        let shape = RoundedRectangle(cornerRadius: 12)
        return VStack(spacing: 0) {
            Button(action: importFiles) {
                WorkspaceImportLabel(title: "Import Files…", symbol: ScanDeskActionLabel.importSymbol)
            }
            .help("Import images or PDF files")
            .disabled(!canImportFiles)
            Divider().padding(.horizontal, ScanDeskStyle.standard)
            Button(action: startScan) {
                WorkspaceImportLabel(title: "Scan", symbol: "scanner")
            }
            .help("Scan using the current settings")
            .disabled(!canScan)
            Divider().padding(.horizontal, ScanDeskStyle.standard)
            WorkspaceImportLabel(title: "Import from iPhone or iPad", symbol: "iphone")
                .accessibilityHidden(true)
                .overlay { cameraButton(isWorkspaceRow: true) }
                .disabled(!canImportFiles)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 310)
        .background(ScanDeskStyle.window, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(ScanDeskStyle.separator)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var statusBar: some View {
        HStack(spacing: ScanDeskStyle.standard) {
            HStack(spacing: ScanDeskStyle.tight) {
                if scanner.isBusy || document.checkingBlankPages || document.findingRedactions {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                Text(status)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(status)
            }

            if document.findingRedactions {
                Button("Cancel Search", action: document.cancelRedactionSearch)
                    .controlSize(.small)
            } else if document.redactionReview != nil {
                Button("Review Redactions…") { showingRedactionReview = true }
                    .controlSize(.small)
            } else if document.hasRedactions {
                Label("Redactions", systemImage: "rectangle.fill")
                    .foregroundStyle(.secondary)
                    .help("Exported and shared copies include the redactions on these pages.")
            }

            Spacer(minLength: 0)

            if document.selectedPageIDs.count > 1 {
                Text("\(document.selectedPageIDs.count) selected")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            } else if let index = document.selectedIndex {
                Text("Page \(index + 1) of \(document.pages.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }

            Divider().frame(height: 14)
            MCPStatusButton(localMCP: localMCP)
                .controlSize(.small)
                .fixedSize()
        }
        .font(ScanDeskStyle.metadata)
        .padding(.horizontal, ScanDeskStyle.standard)
        .padding(.vertical, ScanDeskStyle.compact)
    }

    private var status: String {
        if scanner.isBusy { return scanner.status }
        if document.preparingShare { return "Preparing PDF to share…" }
        if document.exportingSelection { return "Exporting selected pages…" }
        if document.exporting { return "Exporting PDF…" }
        if document.recognizingText { return "Recognizing text…" }
        if document.findingRedactions { return "Finding text to redact…" }
        if document.checkingBlankPages { return "Checking for blank pages…" }
        if let markup = document.inlineMarkup { return markup.tool.instruction }
        if !document.message.isEmpty { return document.message }
        return scanner.status
    }
}

private struct PDFNameEditor: View {
    @State var naming: ScanFilename
    @State var loadedSuggestion: ScanDocument.PDFNameSuggestion?
    let suggestion: ScanDocument.PDFNameSuggestion?
    let date: Date
    let pageCount: Int
    let redacted: Bool
    let apply: (ScanFilename, ScanDocument.PDFNameSuggestion?) -> Void
    let cancel: () -> Void
    @State private var showingAdvanced = false
    private let columnWidth: CGFloat = 340
    private let advancedWidth: CGFloat = 206

    private var hasAdvanced: Bool {
        naming.options.pattern.includesSeparator || (naming.options.pattern == .custom && (usesDate || usesTime))
    }
    private var usesDate: Bool { naming.options.template.contains("{date}") }
    private var usesTime: Bool { naming.options.template.contains("{time}") }
    private var expanded: Bool { showingAdvanced && hasAdvanced }

    var body: some View {
        let filename = naming.filename(date: date, pageCount: pageCount, redacted: redacted)
        VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
            if let suggestion {
                if loadedSuggestion == suggestion {
                    Text("Suggested by \(suggestion.clientName)")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: ScanDeskStyle.tight) {
                        Text("\(suggestion.clientName) suggested \(suggestion.title)")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(2).truncationMode(.middle)
                        Button("Use Suggestion") {
                            naming.useSuggestedTitle(suggestion.title)
                            loadedSuggestion = suggestion
                        }
                    }
                    .frame(maxWidth: columnWidth, alignment: .leading)
                }
            }
            HStack(alignment: .top, spacing: ScanDeskStyle.roomy) {
                VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                    Picker("Filename pattern", selection: $naming.options.pattern) {
                        ForEach(ScanFilename.Pattern.allCases, id: \.self) { pattern in
                            Text(pattern.label).tag(pattern)
                        }
                    }
                    primaryFields
                    if hasAdvanced {
                        Button(expanded ? "Hide Advanced" : "Advanced…",
                               systemImage: expanded ? "chevron.left" : "chevron.right") {
                            showingAdvanced.toggle()
                        }
                    }
                }
                .frame(width: columnWidth, alignment: .leading)
                if expanded { advancedFields.frame(width: advancedWidth, alignment: .leading) }
            }
            Divider()
            LabeledContent("Preview") {
                Text(filename ?? "Check the filename pattern")
                    .foregroundStyle(filename == nil ? Color.red : Color.primary)
                    .lineLimit(2).truncationMode(.middle)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply") { apply(naming, loadedSuggestion) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(filename == nil)
            }
        }
        .frame(width: expanded ? columnWidth + ScanDeskStyle.roomy + advancedWidth : columnWidth, alignment: .leading)
        .padding(ScanDeskStyle.standard)
        .fixedSize()
        .onChange(of: naming.options.pattern) {
            if !hasAdvanced { showingAdvanced = false }
        }
    }

    @ViewBuilder
    private var primaryFields: some View {
        switch naming.options.pattern {
        case .name:
            nameField
        case .dateThenName:
            HStack(alignment: .top, spacing: ScanDeskStyle.compact) {
                dateField
                nameField
            }
        case .nameThenDate:
            HStack(alignment: .top, spacing: ScanDeskStyle.compact) {
                nameField
                dateField
            }
        case .timestamp:
            HStack(alignment: .top, spacing: ScanDeskStyle.compact) {
                dateField
                timeField
            }
        case .custom:
            field("Custom pattern") {
                TextField("Custom pattern", text: $naming.options.customTemplate)
                    .help("Combine {name}, {date}, {time}, and {pages} with literal text.")
            }
            if naming.options.includesName { nameField }
            Text("Use {name}, {date}, {time}, or {pages} in the pattern.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var nameField: some View {
        field("Document name") {
            TextField("Document name", text: $naming.title, prompt: Text(ScanFilename.defaultTitle))
                .accessibilityLabel("Document name")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var dateField: some View {
        field("Date format") {
            Picker("Date format", selection: $naming.options.dateFormat) {
                ForEach(ScanFilename.DateFormat.allCases, id: \.self) { format in Text(format.label).tag(format) }
            }
            .labelsHidden()
        }
    }

    private var timeField: some View {
        field("Time format") {
            Picker("Time format", selection: $naming.options.timeFormat) {
                ForEach(ScanFilename.TimeFormat.allCases, id: \.self) { format in Text(format.label).tag(format) }
            }
            .labelsHidden()
        }
    }

    private var advancedFields: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
            if naming.options.pattern.includesSeparator {
                field("Separator") {
                    Picker("Separator", selection: $naming.options.separator) {
                        ForEach(ScanFilename.Separator.allCases, id: \.self) { separator in Text(separator.label).tag(separator) }
                    }
                    .labelsHidden()
                }
            }
            if naming.options.pattern == .custom {
                if usesDate { dateField }
                if usesTime { timeField }
            }
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.tight) {
            Text(label).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            content()
        }
    }
}

private struct SharePDFButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let isPreparing: Bool
    let prepare: @MainActor () async -> URL?

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "Share PDF…", target: context.coordinator, action: #selector(Coordinator.share(_:)))
        button.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.toolTip = "Share the current document as a PDF"
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        button.setAccessibilityLabel(isPreparing ? "Preparing PDF…" : "Share PDF…")
        button.isEnabled = isEnabled
        context.coordinator.prepare = prepare
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator: NSObject, NSSharingServicePickerDelegate {
        var prepare: (@MainActor () async -> URL?)?
        private var picker: NSSharingServicePicker?

        @objc func share(_ button: NSButton) {
            guard let prepare else { return }
            Task { [weak self, weak button] in
                guard let url = await prepare(), let self, let button, button.window != nil else { return }
                let picker = NSSharingServicePicker(items: [url as NSURL])
                picker.delegate = self
                self.picker = picker
                picker.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            }
        }

        nonisolated func sharingServicePicker(
            _ sharingServicePicker: NSSharingServicePicker, sharingServicesForItems items: [Any],
            proposedSharingServices: [NSSharingService]
        ) -> [NSSharingService] {
            guard let url = items.first as? URL,
                  let icon = NSImage(systemSymbolName: "folder", accessibilityDescription: nil) else {
                return proposedSharingServices
            }
            let reveal = NSSharingService(title: "Show in Finder", image: icon, alternateImage: nil) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            return proposedSharingServices + [reveal]
        }
    }
}

struct PageThumbnail: View {
    let page: DocumentPage?
    var size: ScanDeskPageTile.Size = .regular
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ScanDeskPageTile(state: state, size: size).task(id: page?.id) {
            guard let page, image == nil, !failed else { return }
            let rendered = await page.renderPreview(maxPixels: 416, priority: .utility)
            guard !Task.isCancelled else { return }
            image = rendered
            failed = rendered == nil
        }
    }

    private var state: ScanDeskPageTile.State {
        if let image { return .ready(image) }
        return failed ? .unavailable : .waiting
    }
}

struct PagePreview: View {
    let page: DocumentPage
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .scaledToFit()
                    .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 5)
                    .accessibilityLabel(page.name)
                    .padding(ScanDeskStyle.roomy)
            } else if failed {
                ScanDeskPreviewState.unavailable
            } else {
                VStack(spacing: 14) {
                    PageThumbnail(page: nil)
                    Text("Loading page preview…").foregroundStyle(.secondary)
                }
            }
        }
        .task {
            let rendered = await page.renderPreview(maxPixels: 1500, priority: .userInitiated)
            guard !Task.isCancelled else { return }
            image = rendered
            failed = rendered == nil
        }
    }
}

private struct ExportPDFPreview: NSViewRepresentable {
    let url: URL
    let pageIndex: Int
    let background: NSColor
    let onPageChange: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePage
        view.autoScales = true
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.pageChanged(_:)),
            name: .PDFViewPageChanged, object: view
        )
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onPageChange = onPageChange
        coordinator.updating = true
        defer { coordinator.updating = false }
        view.backgroundColor = background
        if coordinator.url != url {
            coordinator.url = url
            view.document = PDFDocument(url: url)
        }
        if let page = view.document?.page(at: pageIndex), view.currentPage !== page {
            view.go(to: page)
        }
    }

    final class Coordinator: NSObject {
        var url: URL?
        var updating = false
        var onPageChange: ((Int) -> Void)?

        @objc func pageChanged(_ notification: Notification) {
            guard !updating, let view = notification.object as? PDFView,
                  let document = view.document, let page = view.currentPage else { return }
            onPageChange?(document.index(for: page))
        }
    }
}
