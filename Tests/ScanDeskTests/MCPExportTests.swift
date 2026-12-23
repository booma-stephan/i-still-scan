import CoreGraphics
import CoreText
import Foundation
import PDFKit
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class MCPExportTests: XCTestCase {
    @MainActor
    func testExportingSomePagesKeepsOrderAndTheTextJob() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 300, height: 100)
        let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &bounds, nil))
        for label in ["ALPHA", "BRAVO", "CHARLIE"] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 20, y: 40)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: label)), context)
            context.endPDFPage()
        }
        context.closePDF()

        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([input])
        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: nil, exportFolder: folder.path)
        }
        func finish() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while document.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(document.busy)
        }
        let textJob = try XCTUnwrap(call(.init(command: .getOCRText)).job?.id)
        try await finish()
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: textJob)).ocrText)

        for bad in [[], [0], [4], [1, 1]] {
            var request = ScanRequest(command: .exportPDF, filename: "bad.pdf", searchable: false)
            request.pages = bad
            XCTAssertNotNil(call(request).error)
        }
        var request = ScanRequest(command: .exportPDF, filename: "part.pdf", searchable: false)
        request.pages = [3, 1]
        XCTAssertNil(call(request).error)
        try await finish()

        let job = try XCTUnwrap(call(.init(command: .status)).status?.exportJob)
        XCTAssertEqual(job.state, .completed, job.message ?? "")
        let output = try XCTUnwrap(PDFDocument(url: folder.appendingPathComponent("part.pdf")))
        XCTAssertEqual((0..<output.pageCount).map { output.page(at: $0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }, ["CHARLIE", "ALPHA"])
        XCTAssertEqual(document.pages.count, 3)
        XCTAssertNil(document.pdfPreviewURL)
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: textJob)).ocrText)
    }

    @MainActor
    func testExportUsesTheOpenQueueAndProtectsExistingFiles() async throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        var bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let input = folder.appendingPathComponent("input.pdf")
        let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &bounds, nil))
        context.beginPDFPage(nil)
        context.fill(bounds)
        context.endPDFPage()
        context.closePDF()

        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([input])
        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: nil, exportFolder: folder.path)
        }

        XCTAssertEqual(call(ScanRequest(command: .status)).status?.pageCount, 1)
        XCTAssertNotNil(call(ScanRequest(command: .exportPDF, filename: "../escape.pdf", searchable: false)).error)
        XCTAssertNotNil(call(ScanRequest(command: .exportPDF, filename: "input.pdf", searchable: false)).error)
        XCTAssertNotNil(call(ScanRequest(command: .exportPDF, filename: "ocr.pdf")).error)

        let response = call(ScanRequest(command: .exportPDF, filename: "export.pdf", searchable: false))
        let jobID = try XCTUnwrap(response.job?.id)
        XCTAssertEqual(response.job?.state, .running)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while document.exporting, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let job = try XCTUnwrap(call(ScanRequest(command: .status)).status?.exportJob)
        let destination = folder.appendingPathComponent("export.pdf")
        XCTAssertEqual(job.id, jobID)
        XCTAssertEqual(job.state, .completed, job.message ?? "")
        XCTAssertEqual(job.path, destination.path)
        XCTAssertEqual(PDFDocument(url: destination)?.pageCount, 1)

        let before = try Data(contentsOf: destination)
        XCTAssertThrowsError(try PDFExport.write(pages: document.pages, to: destination, indra: nil, overwrite: false))
        XCTAssertEqual(try Data(contentsOf: destination), before)
    }
}
