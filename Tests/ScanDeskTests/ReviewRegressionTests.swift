import AppKit
import CoreText
import PDFKit
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class ReviewRegressionTests: XCTestCase {
    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func pdf(in directory: URL, pages: Int = 2) throws -> URL {
        let url = directory.appendingPathComponent("source.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 20, y: 20, width: 30, height: 60))
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    func testIntakeBudgetsAndSymbolicLinksLeaveNoPartialImport() throws {
        let directory = try folder()
        let input = try pdf(in: directory)
        let link = directory.appendingPathComponent("link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: input)
        let result = try DocumentImport.load([.file(input), .file(link)], into: directory, pageLimit: 1)
        XCTAssertTrue(result.pages.isEmpty)
        XCTAssertEqual(result.failures.count, 2)
        let overBudget = try DocumentImport.load([.file(input)], into: directory, byteLimit: 1)
        XCTAssertTrue(overBudget.pages.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["link.pdf", "source.pdf"])
    }

    @MainActor
    func testRecoveredDraftRestoresIDsOrderMarkupAndReset() async throws {
        let root = try folder()
        let draft = root.appendingPathComponent("Draft")
        let input = try pdf(in: root)
        var document: ScanDocument? = ScanDocument(recoveryDirectory: draft)
        await document?.importFiles([input])
        let first = try XCTUnwrap(document?.pages.first)
        let rect = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.2)
        let mark = try XCTUnwrap(PageMarkup.redaction(in: rect, basis: .init()))
        XCTAssertTrue(document?.editPageMarkup(first.version, markup: [mark]) == true)
        document?.moveSelection(by: 1)
        let versions = document?.pages.map(\.version)
        XCTAssertNil(ScanDocument(recoveryDirectory: draft).workspace, "A second writer must leave the draft alone.")
        document = nil
        let restored = ScanDocument(recoveryDirectory: draft)
        XCTAssertNil(restored.errorMessage)
        XCTAssertEqual(restored.pages.map(\.version), versions)
        XCTAssertTrue(restored.hasRedactions)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.file.path))
        restored.newDocument()
        XCTAssertTrue(restored.pages.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.file.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
    }

    @MainActor
    func testMissingOriginalSidesCannotBePairedEvenWhenCountsMatch() async throws {
        let root = try folder()
        let input = try pdf(in: root, pages: 3)
        let document = ScanDocument()
        await document.importFiles([input])
        await document.importFiles([input])
        let original = document.pages
        XCTAssertTrue(document.confirmImportedPair)
        document.selection = original[0].id
        document.removeSelection()
        document.selection = original[4].id
        document.removeSelection()
        XCTAssertFalse(document.canApplyDuplex)
        let ids = document.pages.map(\.id)
        document.applyDuplex()
        XCTAssertEqual(document.pages.map(\.id), ids)
    }

    @MainActor
    func testClientGrantsScopesOwnershipAndRevocation() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let mcp = LocalMCP(defaults: defaults)
        let first = try XCTUnwrap(mcp.pair(name: "Scan client", scopes: [.scan]))
        let second = try XCTUnwrap(mcp.pair(name: "Another client", scopes: [.scan]))
        let job = ScanJob()
        func call(_ command: ScanCommand, _ token: String?, id: UUID? = nil) -> ScanReply {
            var request = ScanRequest(command: command, jobID: id)
            request.pairingToken = token
            return mcp.dispatch(.tool(request)) { _ in ScanReply(job: job) }
        }
        XCTAssertNotNil(call(.status, nil).error)
        XCTAssertNotNil(call(.getOCRText, first).error)
        XCTAssertEqual(call(.startScan, first).job?.id, job.id)
        XCTAssertNotNil(call(.cancelScan, second, id: job.id).error)
        XCTAssertNil(call(.cancelScan, first, id: job.id).error)
        let saved = try XCTUnwrap(defaults.data(forKey: "localMCPGrants"))
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(first))
        mcp.revoke(mcp.grants[0].id)
        XCTAssertNotNil(call(.status, first).error)
    }

    @MainActor
    func testCancelledShareReleasesOnlyItsLeaseAndSavedOutputSurvivesReset() async throws {
        let root = try folder()
        let input = try pdf(in: root)
        let document = ScanDocument()
        await document.importFiles([input])
        let first = await document.prepareSharedPDF(searchable: false, indra: nil)
        let second = await document.prepareSharedPDF(searchable: false, indra: nil)
        let cancelled = try XCTUnwrap(first)
        let handedOff = try XCTUnwrap(second)
        document.releaseShare(cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cancelled.path))
        document.newDocument()
        XCTAssertTrue(FileManager.default.fileExists(atPath: handedOff.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
    }

    func testCleanFinderCopyDropsExistingPDFText() throws {
        let root = try folder()
        let source = root.appendingPathComponent("text.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try XCTUnwrap(CGContext(source as CFURL, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 10, y: 40)
        let text = NSAttributedString(string: "Fixture text", attributes: [.font: NSFont.systemFont(ofSize: 14)])
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        context.endPDFPage()
        context.closePDF()
        XCTAssertTrue(PDFDocument(url: source)?.string?.contains("Fixture text") == true)
        let original = try XCTUnwrap(DocumentPage.pages(at: source, name: "Text").first)
        let copy = try PageFilePromise(page: original, number: 1, pageCount: 1, cleanCopy: true)
        let url = root.appendingPathComponent(copy.filename)
        try copy.write(to: url)
        let output = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(output.pageCount, 1)
        XCTAssertFalse(output.string?.contains("Fixture text") == true)
    }

    func testScannerDeliveryDeduplicatesAndReconcilesGrowingTIFF() throws {
        let root = try folder()
        let url = root.appendingPathComponent("scan.tiff")
        let bmp = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8,
                                                 samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                                 bytesPerRow: 0, bitsPerPixel: 0))
        let image = try XCTUnwrap(bmp.cgImage)
        func write(_ frames: Int) throws {
            let buffer = NSMutableData()
            let writer = try XCTUnwrap(CGImageDestinationCreateWithData(buffer, "public.tiff" as CFString, frames, nil))
            for _ in 0..<frames { CGImageDestinationAddImage(writer, image, nil) }
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            try (buffer as Data).write(to: url)
        }
        var ledger = ScanDelivery()
        try write(1)
        let entry = try XCTUnwrap(ScanDelivery.entry(url))
        let first = try XCTUnwrap(ledger.receive(entry, into: root, final: true))
        XCTAssertNil(try ledger.receive(entry, into: root, final: true))
        try write(2)
        let second = try XCTUnwrap(ledger.receive(try XCTUnwrap(ScanDelivery.entry(url)), into: root, final: true))
        XCTAssertEqual(second.1, first.0)
        XCTAssertEqual(ledger.orderedSnapshots, [second.0])
        XCTAssertEqual(try DocumentPage.pages(at: second.0, name: "Latest").count, 2)
        XCTAssertEqual(try DocumentPage.pages(at: first.0, name: "Original").count, 1)
    }
}
