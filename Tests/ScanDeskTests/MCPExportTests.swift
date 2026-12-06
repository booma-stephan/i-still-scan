import CoreGraphics
import Foundation
import PDFKit
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class MCPExportTests: XCTestCase {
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
