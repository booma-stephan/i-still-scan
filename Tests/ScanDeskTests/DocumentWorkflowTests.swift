import AppKit
import Combine
import CoreGraphics
import CoreTransferable
import Darwin
import Foundation
import ImageIO
import PDFKit
import ScanDeskBridge
import UniformTypeIdentifiers
import XCTest
@testable import ScanDesk

final class DocumentWorkflowTests: XCTestCase {
    @MainActor
    func testMultiSelectionKeepsPreviewAndSinglePageEditsInSync() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        await document.importFiles([fixture.input])
        let ids = document.pages.map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(document.selectedPageIDs, [ids[0]])

        document.selectPages(Set(ids + [UUID()]), primary: ids[1])
        XCTAssertEqual(document.selectedIndex, 1)
        document.selectPreviewPage(ids[0])
        XCTAssertEqual(document.selectedPageIDs, Set(ids))
        XCTAssertEqual(document.selectedIndex, 0)
        document.moveSelection(by: 1)
        document.removeSelection()
        XCTAssertEqual(document.pages.map(\.id), ids)

        let bytes = Int64(try Data(contentsOf: fixture.input).count)
        XCTAssertEqual(DocumentInfo.sourceByteCount(Set(document.pages.map(\.file))), bytes)
        document.selection = ids[0]
        document.removeSelection()
        XCTAssertEqual(document.selectedPageIDs, [ids[1]])
        XCTAssertEqual(document.selectedIndex, 0)
    }

    func testPDFContentKeepsItsPositionAtThumbnailAndPreviewSizes() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let page = try XCTUnwrap(try DocumentPage.pages(at: fixture.input, name: "Input").first)

        for size in [50, 400] {
            let image = try page.render(maxPixels: size)
            let data = try XCTUnwrap(image.dataProvider?.data)
            let pixels = try XCTUnwrap(CFDataGetBytePtr(data))
            // The first page has a black square between 10% and 30% of its width.
            let column = (image.width / 5) * (image.bitsPerPixel / 8)
            XCTAssertTrue((0..<image.height).contains { row in
                pixels[row * image.bytesPerRow + column] < 16
            }, "PDF content should occupy the same part of a \(size)-pixel render")
        }
    }

    @MainActor
    func testContinuityCameraImportsOriginalPagesAndRejectsCaptureAfterReset() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let data = try Data(contentsOf: fixture.input)
        let page = try XCTUnwrap(try DocumentPage.pages(at: fixture.input, name: "Input").first)
        let tiff = try XCTUnwrap(NSBitmapImageRep(cgImage: page.render(maxPixels: 100)).tiffRepresentation)

        let scan = NSPasteboardItem()
        XCTAssertTrue(scan.setData(tiff, forType: .tiff))
        XCTAssertTrue(scan.setData(data, forType: .pdf))
        let photo = NSPasteboardItem()
        XCTAssertTrue(photo.setData(tiff, forType: .tiff))
        let file = NSPasteboardItem()
        XCTAssertTrue(file.setString(fixture.input.absoluteString, forType: .fileURL))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(pasteboard.writeObjects([scan, photo, file]))
        let inputs = ContinuityCameraImport.inputs(from: pasteboard)
        XCTAssertEqual(inputs.count, 3)

        let document = ScanDocument()
        try fixture.installOCR()
        document.setBackgroundOCREngine(fixture.executable)
        let receive = try XCTUnwrap(document.prepareCameraImport())
        XCTAssertTrue(receive(inputs))
        try await waitUntil { document.pages.count == 5 }
        XCTAssertEqual(document.pages.map { $0.file.pathExtension }, ["pdf", "pdf", "tiff", "pdf", "pdf"])
        XCTAssertNil(document.errorMessage)
        try await waitUntil { document.recognizingPageIDs.isEmpty }
        let cameraPDF = await document.prepareSharedPDF(searchable: true, indra: fixture.executable)
        let output = try XCTUnwrap(PDFDocument(url: XCTUnwrap(cameraPDF)))
        XCTAssertEqual(output.pageCount, 5)
        XCTAssertTrue(output.page(at: 2)?.string?.contains("CACHED TEXT") == true, "The camera photo should also be searchable.")
        XCTAssertEqual(try fixture.invocationCount(), 1)

        let previousDocument = try XCTUnwrap(document.prepareCameraImport())
        document.newDocument()
        XCTAssertFalse(previousDocument(inputs))
        XCTAssertTrue(document.pages.isEmpty)
    }

    @MainActor
    func testImportedPDFRecognizesEachPageAndSaveReusesInFlightRecognition() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installOCR(pauseAfterFirstPage: true)
        let document = ScanDocument()
        document.setBackgroundOCREngine(fixture.executable)
        await document.importFiles([fixture.input])
        let ids = document.pages.map(\.id)
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(document.recognizingPageIDs, Set(ids))
        try await waitUntil { document.recognizingPageIDs == [ids[1]] }

        let plainPDF = await document.prepareSharedPDF(searchable: false, indra: fixture.executable)
        let plain = try XCTUnwrap(PDFDocument(url: XCTUnwrap(plainPDF)))
        XCTAssertFalse(plain.string?.contains("CACHED TEXT") == true)
        XCTAssertEqual(document.recognizingPageIDs, [ids[1]])

        document.moveSelection(by: 1)
        XCTAssertEqual(document.pages.map(\.id), [ids[1], ids[0]])
        let save = Task { await document.prepareSharedPDF(searchable: true, indra: fixture.executable) }
        try await waitUntil { document.exporting }
        XCTAssertEqual(try fixture.invocationCount(), 1)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try fixture.invocationCount(), 1)
        try Data().write(to: fixture.resumeOCR)
        let savedPDF = await save.value
        let output = try XCTUnwrap(PDFDocument(url: XCTUnwrap(savedPDF)))
        XCTAssertTrue(output.page(at: 0)?.string?.contains("CACHED TEXT 2") == true)
        XCTAssertTrue(output.page(at: 1)?.string?.contains("CACHED TEXT 1") == true)
        XCTAssertEqual(try fixture.invocationCount(), 1)
        XCTAssertTrue(document.recognizingPageIDs.isEmpty)
    }

    @MainActor
    func testScannerRecognizesPagesDuringThePassAndReplacesGrowingTIFFResults() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installOCR(pauseAfterFirstPage: true)
        let first = try fixture.scanImage(frames: 1)
        let grown = try fixture.scanImage(frames: 2)
        let document = ScanDocument()
        document.setBackgroundOCREngine(fixture.executable)
        XCTAssertTrue(document.startScan(automaticDuplex: false, acquire: { _, _ in true }))

        document.addScan(first, dpi: 300)
        let original = try XCTUnwrap(document.pages.first)
        XCTAssertEqual(document.recognizingPageIDs, [original.id])
        try await waitUntil { document.recognizingPageIDs.isEmpty }
        XCTAssertEqual(try fixture.invocationCount(), 1, "The first page should finish OCR during the scan pass.")

        document.addScan(grown, replacing: original.file, dpi: 300)
        let currentIDs = Set(document.pages.map(\.id))
        XCTAssertEqual(currentIDs.count, 2)
        XCTAssertFalse(currentIDs.contains(original.id))
        XCTAssertEqual(document.recognizingPageIDs, currentIDs)
        document.finishScan(.cancelled, scannerStatus: "Cancelled after receiving pages.")

        try Data().write(to: fixture.resumeOCR)
        let savedPDF = await document.prepareSharedPDF(searchable: true, indra: fixture.executable)
        let output = try XCTUnwrap(PDFDocument(url: XCTUnwrap(savedPDF)))
        XCTAssertEqual(output.pageCount, 2)
        XCTAssertTrue(output.page(at: 0)?.string?.contains("CACHED TEXT 1") == true)
        XCTAssertTrue(output.page(at: 1)?.string?.contains("CACHED TEXT 2") == true)
        XCTAssertEqual(try fixture.invocationCount(), 2, "Save should reuse the replacement scan's recognition.")
        XCTAssertTrue(document.recognizingPageIDs.isEmpty)
    }

    @MainActor
    func testCancellingSaveLeavesBackgroundOCRRunningAndClearingStopsIt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installStalledOCR()
        let document = ScanDocument()
        document.setBackgroundOCREngine(fixture.executable)
        await document.importFiles([fixture.input])
        try await waitUntil { FileManager.default.fileExists(atPath: fixture.pid.path) }
        let pid = try fixture.processID()
        let save = Task { await document.prepareSharedPDF(searchable: true, indra: fixture.executable) }
        try await waitUntil { document.exporting }
        document.cancelPDF()
        let result = await save.value
        XCTAssertNil(result)
        XCTAssertEqual(document.recognizingPageIDs.count, 2)
        XCTAssertEqual(kill(pid, 0), 0)
        document.newDocument()
        XCTAssertTrue(document.recognizingPageIDs.isEmpty)
        try await waitUntil { kill(pid, 0) == -1 && errno == ESRCH }
    }

    @MainActor
    func testCameraCaptureWaitsForExportSetupAndRevealsItsPages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        await document.importFiles([fixture.input])
        let existing = document.pages.map(\.id)
        document.selectPages(Set(existing), primary: existing.first)
        let receive = try XCTUnwrap(document.prepareCameraImport())
        _ = try XCTUnwrap(document.beginExportSetup(searchable: false))

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let metadata = NSPasteboardItem()
        XCTAssertTrue(metadata.setString("Capture metadata", forType: .string))
        let file = NSPasteboardItem()
        let extensionless = fixture.directory.appendingPathComponent("CameraCapture")
        try FileManager.default.copyItem(at: fixture.input, to: extensionless)
        XCTAssertTrue(file.setString(extensionless.absoluteString, forType: .fileURL))
        XCTAssertTrue(pasteboard.writeObjects([metadata, file]))
        let inputs = ContinuityCameraImport.inputs(from: pasteboard)
        XCTAssertEqual(inputs.count, 1)
        XCTAssertTrue(receive(inputs))
        try FileManager.default.removeItem(at: extensionless)
        XCTAssertTrue(document.hasPendingCameraImport)
        XCTAssertEqual(document.pages.map(\.id), existing)

        document.endExportSetup()
        try await waitUntil { document.pages.count == existing.count * 2 && !document.importing }
        XCTAssertFalse(document.hasPendingCameraImport)
        XCTAssertEqual(document.selection, document.pages[existing.count].id)
        XCTAssertEqual(document.message, "Added \(existing.count) pages from iPhone or iPad.")
        XCTAssertNil(document.errorMessage)
    }

    @MainActor
    func testFinderFileURLCanBeDroppedAndImported() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let provider = NSItemProvider()
        let data = fixture.input.dataRepresentation
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
            completion(data, nil)
            return nil
        }
        let file = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: DocumentImport.DroppedFile.self) {
                continuation.resume(with: $0)
            }
        }

        let document = ScanDocument()
        await document.importFiles([file.url])
        XCTAssertEqual(document.pages.count, 2)
        XCTAssertNil(document.errorMessage)
    }

    @MainActor
    func testNewDeletesSourcesAndCacheButKeepsSharedAttachments() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        await document.importFiles([fixture.input])
        let source = try XCTUnwrap(document.pages.first?.file)
        let sharedResult = await document.prepareSharedPDF(searchable: false, indra: nil)
        let shared = try XCTUnwrap(sharedResult)
        let cache = try XCTUnwrap(document.pdfPreviewURL)
        let workspace = try XCTUnwrap(document.workspace)
        let orphanScan = workspace.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: orphanScan, withIntermediateDirectories: false)
        try Data("unfinished scan".utf8).write(to: orphanScan.appendingPathComponent("Scan.tiff"))

        document.newDocument()

        XCTAssertTrue(document.pages.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanScan.path))
        XCTAssertEqual(PDFDocument(url: shared)?.pageCount, 2)
        XCTAssertEqual(PDFDocument(url: fixture.input)?.pageCount, 2)
        XCTAssertNil(document.errorMessage)
    }

    @MainActor
    func testShareReusesPrivateExportAndInvalidatesForEditsAndSettings() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let preference = "pdfExportCompression"
        let oldPreference = UserDefaults.standard.object(forKey: preference)
        defer { UserDefaults.standard.set(oldPreference, forKey: preference) }
        UserDefaults.standard.set("balanced", forKey: preference)
        try fixture.installOCR()
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([fixture.input])
        let reply = document.handleMCP(.init(command: .exportPDF, filename: "export.pdf"), scanner: scanner,
                                       indra: fixture.executable, exportFolder: fixture.directory.path)
        XCTAssertNotNil(reply.job)
        try await waitUntil { !document.exporting }
        XCTAssertFalse(document.hasUnexportedPages)
        XCTAssertEqual(try fixture.invocationCount(), 1)
        // The cache must not trust a user-editable exported file.
        try Data("replaced externally".utf8).write(to: fixture.directory.appendingPathComponent("export.pdf"))
        let preview = try XCTUnwrap(document.pdfPreviewURL)
        var previewChanges: [URL?] = []
        let observer = document.$pdfPreviewURL.dropFirst().sink { previewChanges.append($0) }
        let sharedResult = await document.prepareSharedPDF(searchable: true, indra: fixture.executable)
        observer.cancel()
        XCTAssertEqual(document.pdfPreviewURL, preview)
        XCTAssertTrue(previewChanges.isEmpty, "Reusing the prepared PDF should keep the same preview on screen.")
        let shared = try XCTUnwrap(sharedResult)
        XCTAssertTrue(PDFDocument(url: shared)?.string?.contains("CACHED TEXT") == true)
        XCTAssertEqual(try fixture.invocationCount(), 1)
        _ = await document.prepareSharedPDF(searchable: true, indra: fixture.executable)
        XCTAssertEqual(try fixture.invocationCount(), 1)

        UserDefaults.standard.set("strong", forKey: preference)
        _ = await document.prepareSharedPDF(searchable: true, indra: fixture.executable)
        XCTAssertEqual(try fixture.invocationCount(), 1)
        let otherEngine = fixture.directory.appendingPathComponent("other-indra")
        try FileManager.default.copyItem(at: fixture.executable, to: otherEngine)
        _ = await document.prepareSharedPDF(searchable: true, indra: otherEngine)
        XCTAssertEqual(try fixture.invocationCount(), 2)
        document.selection = document.pages[1].id
        document.moveSelection(by: -1)
        _ = await document.prepareSharedPDF(searchable: true, indra: otherEngine)
        XCTAssertEqual(try fixture.invocationCount(), 3)
        let plainResult = await document.prepareSharedPDF(searchable: false, indra: otherEngine)
        let plain = try XCTUnwrap(plainResult)
        XCTAssertFalse(PDFDocument(url: plain)?.string?.contains("CACHED TEXT") == true)
    }

    @MainActor
    func testSelectionExportUsesDocumentOrderAndPreservesTheFullExportAndOCR() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([fixture.input, fixture.input])
        let ids = document.pages.map(\.id)
        XCTAssertEqual(ids.count, 4)
        let markers = ["FIRST PAGE", "SECOND PAGE", "THIRD PAGE", "FOURTH PAGE"]
        let cases = zip(ids, markers).map { id, marker in
            "*\(id.uuidString).png) marker='\(marker)' ;;"
        }.joined(separator: "\n")
        try fixture.script("""
        for file in "$@"; do
            case "$file" in
                \(cases)
                *) continue ;;
            esac
            printf '{"file":"%s","page":0,"source":"ocr","lines":[{"text":"%s","box":[1,1,80,20]}]}\\n' "$file" "$marker"
        done
        """)
        let folder = fixture.directory
        let full = folder.appendingPathComponent("Complete.pdf")
        let fullResult = await document.exportPDF(to: full, searchable: true, indra: fixture.executable, compression: .balanced)
        XCTAssertEqual(fullResult?.textPages, markers)
        let preview = try XCTUnwrap(document.pdfPreviewURL)
        let workspace = try XCTUnwrap(document.workspace)
        let files = FileManager.default
        let cachedFiles = try files.contentsOfDirectory(atPath: workspace.path).sorted()
        let textJob = try XCTUnwrap(document.handleMCP(.init(command: .getOCRText), scanner: scanner,
                                                       indra: fixture.executable, exportFolder: "").job)

        document.selectPages([ids[3], ids[1]], primary: ids[3])
        let selected = folder.appendingPathComponent("Selected.pdf")
        let selectedResult = await document.exportPDF(to: selected, searchable: true, indra: fixture.executable,
                                                      compression: .strong, selectedPageIDs: document.selectedPageIDs)
        XCTAssertEqual(selectedResult?.ocrPages, 2)
        XCTAssertEqual(selectedResult?.textPages, [markers[1], markers[3]])
        let pdf = try XCTUnwrap(PDFDocument(url: selected))
        XCTAssertEqual(pdf.pageCount, 2)
        XCTAssertTrue(pdf.page(at: 0)?.string?.contains(markers[1]) == true)
        XCTAssertTrue(pdf.page(at: 1)?.string?.contains(markers[3]) == true)

        XCTAssertEqual(document.pages.map(\.id), ids)
        XCTAssertEqual(document.selectedPageIDs, [ids[1], ids[3]])
        XCTAssertEqual(document.selection, ids[3])
        XCTAssertEqual(document.pdfPreviewURL, preview)
        XCTAssertEqual(document.pdfFilename, "Complete.pdf")
        XCTAssertEqual(document.exportedByteCount, fullResult?.fileSize)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: workspace.path).sorted(), cachedFiles)
        let pageThree = document.handleMCP(.init(command: .getOCRText, jobID: textJob.id, page: 3),
                                           scanner: scanner, indra: fixture.executable, exportFolder: "")
        XCTAssertEqual(pageThree.ocrText?.text, markers[2])
    }

    @MainActor
    func testSelectionExportBeforeFullSaveKeepsTheDocumentUnsaved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        await document.importFiles([fixture.input])
        let selected = fixture.directory.appendingPathComponent("Selected.pdf")
        let pageID = try XCTUnwrap(document.selection)
        let invalid = await document.exportPDF(to: selected, searchable: false, indra: nil,
                                               compression: .none, selectedPageIDs: [pageID, UUID()])
        XCTAssertNil(invalid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))

        let result = await document.exportPDF(to: selected, searchable: false, indra: nil,
                                              compression: .none, selectedPageIDs: [pageID])
        XCTAssertNotNil(result)
        XCTAssertEqual(PDFDocument(url: selected)?.pageCount, 1)
        XCTAssertTrue(document.hasUnexportedPages)
        XCTAssertNil(document.pdfPreviewURL)
        XCTAssertNil(document.exportedByteCount)
    }

    @MainActor
    func testImportRunsOffMainActorAndBlocksConflictingOperations() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let started = expectation(description: "Background importer started")
        let release = DispatchSemaphore(value: 0)
        let document = ScanDocument()
        let scanner = ScannerController()
        let task = Task {
            await document.importFiles([fixture.input]) { urls, workspace in
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
                guard release.wait(timeout: .now() + 3) == .success else { throw POSIXError(.ETIMEDOUT) }
                return try DocumentImport.load(urls, into: workspace)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(document.importing)
        XCTAssertTrue(document.handleMCP(.init(command: .status), scanner: scanner, indra: nil, exportFolder: "").status?.importing == true)
        XCTAssertNotNil(document.handleMCP(.init(command: .exportPDF, filename: "busy.pdf", searchable: false),
                                            scanner: scanner, indra: nil, exportFolder: fixture.directory.path).error)
        await document.importFiles([fixture.input])
        document.newDocument()
        release.signal()
        await task.value
        XCTAssertFalse(document.importing)
        XCTAssertEqual(document.pages.count, 2)
        XCTAssertNil(document.errorMessage)
    }

    @MainActor
    func testPartialImportKeepsReadablePagesAndReportsFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        await document.importFiles([fixture.input, fixture.directory.appendingPathComponent("missing.pdf")])
        XCTAssertEqual(document.pages.count, 2)
        XCTAssertNotNil(document.errorMessage)
        XCTAssertFalse(document.importing)
    }

    @MainActor
    func testParentCancellationAndCancelButtonReleaseOCRAndQueue() async throws {
        for cancelParent in [true, false] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            try fixture.installStalledOCR()
            let document = ScanDocument()
            await document.importFiles([fixture.input])
            let task = Task { await document.prepareSharedPDF(searchable: true, indra: fixture.executable) }
            try await waitUntil { FileManager.default.fileExists(atPath: fixture.pid.path) }
            let pid = try fixture.processID()
            let cancelledAt = ContinuousClock.now
            if cancelParent { task.cancel() } else { document.cancelPDF() }
            let result = await task.value
            XCTAssertNil(result)
            XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(3))
            XCTAssertFalse(document.exporting)
            XCTAssertNil(document.errorMessage)
            XCTAssertEqual(kill(pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
            document.newDocument()
            XCTAssertTrue(document.pages.isEmpty)
        }
    }

    func testOCRTimeoutKillsProcessAndPreservesPreviousDestination() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installStalledOCR()
        let destination = fixture.directory.appendingPathComponent("saved.pdf")
        let previous = Data("previous document".utf8)
        try previous.write(to: destination)
        let pages = try DocumentPage.pages(at: fixture.input, name: "input")
        let started = ContinuousClock.now
        // Give the fixture process time to write its PID before testing termination.
        XCTAssertThrowsError(try PDFExport.write(pages: pages, to: destination, indra: fixture.executable,
                                                ocrInactivityTimeout: 1)) { error in
            XCTAssertTrue(error.localizedDescription.contains("No page finished"))
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))
        XCTAssertEqual(try Data(contentsOf: destination), previous)
        XCTAssertEqual(kill(try fixture.processID(), 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }

    private struct Fixture {
        let directory: URL
        var input: URL { directory.appendingPathComponent("input.pdf") }
        var executable: URL { directory.appendingPathComponent("indra-ocr") }
        var invocations: URL { directory.appendingPathComponent("invocations") }
        var pid: URL { directory.appendingPathComponent("pid") }
        var resumeOCR: URL { directory.appendingPathComponent("resume-ocr") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("scandesk-regression-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            var bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
            let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &bounds, nil))
            for position in [10, 30] {
                context.beginPDFPage(nil)
                context.fill(CGRect(x: position, y: 10, width: 20, height: 20))
                context.endPDFPage()
            }
            context.closePDF()
        }

        func scanImage(frames: Int) throws -> URL {
            let url = directory.appendingPathComponent("scan-\(frames).tiff")
            let page = try XCTUnwrap(DocumentPage.pages(at: input, name: "Fixture").first)
            let image = try page.render(maxPixels: 100)
            let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, frames, nil))
            for _ in 0..<frames { CGImageDestinationAddImage(file, image, nil) }
            XCTAssertTrue(CGImageDestinationFinalize(file))
            return url
        }

        func installOCR(pauseAfterFirstPage: Bool = false) throws {
            let pause = pauseAfterFirstPage ? """
                if [ "$page" -eq 1 ]; then
                    tries=0
                    while [ ! -f '\(resumeOCR.path)' ] && [ "$tries" -lt 100 ]; do
                        tries=$((tries + 1))
                        sleep 0.05
                    done
                    [ -f '\(resumeOCR.path)' ] || exit 9
                fi
                """ : ""
            try script("""
            echo run >> '\(invocations.path)'
            page=0
            for file in "$@"; do
                case "$file" in
                    *.png)
                        page=$((page + 1))
                        printf '{"file":"%s","page":0,"source":"ocr","lines":[{"text":"CACHED TEXT %s","box":[1,1,80,20]}]}\n' "$file" "$page"
                        \(pause)
                        ;;
                esac
            done
            """)
        }

        func installStalledOCR() throws {
            try script("""
            trap '' TERM
            echo $$ > '\(pid.path)'
            i=0
            while [ "$i" -lt 100 ]; do
                i=$((i + 1))
                sleep 0.05
            done
            exit 9
            """)
        }

        func script(_ body: String) throws {
            OCRProcessPolicy.instrumentationFiles.withLock { $0.formUnion([invocations, pid, resumeOCR]) }
            try ("#!/bin/sh\n" + body + "\n").write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func invocationCount() throws -> Int { try String(contentsOf: invocations, encoding: .utf8).split(separator: "\n").count }
        func processID() throws -> pid_t { try XCTUnwrap(Int32(String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))) }
        func remove() {
            OCRProcessPolicy.instrumentationFiles.withLock { signals in
                signals = signals.filter { $0.deletingLastPathComponent() != directory }
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
