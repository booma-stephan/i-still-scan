import CoreGraphics
import Foundation
import PDFKit
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class MCPTextTests: XCTestCase {
    func testBoundedUnicodeChunksAndInvalidOffsets() throws {
        let pages = [String(repeating: "\u{0001}🧾e\u{301}", count: 3001), ""]
        let job = UUID()
        var offset = 0
        var reconstructed = ""
        while true {
            let chunk = try XCTUnwrap(OCRTextChunk(jobID: job, pages: pages, page: 1, offset: offset))
            XCTAssertLessThan(try JSONEncoder().encode(ScanReply(ocrText: chunk)).count, 32_768)
            reconstructed += chunk.text
            guard let next = chunk.nextOffset else { XCTAssertEqual(chunk.nextPage, 2); break }
            offset = next
        }
        XCTAssertEqual(reconstructed, pages[0])
        XCTAssertEqual(OCRTextChunk(jobID: job, pages: pages, page: 2, offset: 0)?.text, "")
        XCTAssertNil(OCRTextChunk(jobID: job, pages: pages, page: 0, offset: 0))
        XCTAssertNil(OCRTextChunk(jobID: job, pages: pages, page: 3, offset: 0))
        XCTAssertNil(OCRTextChunk(jobID: job, pages: pages, page: 1, offset: -1))
        XCTAssertNil(OCRTextChunk(jobID: job, pages: pages, page: 2, offset: 1))
    }

    @MainActor
    func testDirectOCRWithoutExportCachesAndInvalidates() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([fixture.input])
        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: fixture.engine, exportFolder: "")
        }
        XCTAssertNotNil(call(.init(command: .getOCRText, page: 0)).error)
        let started = call(.init(command: .getOCRText))
        let id = try XCTUnwrap(started.job?.id)
        XCTAssertTrue(document.busy)
        XCTAssertEqual(call(.init(command: .getOCRText)).job?.id, id)
        XCTAssertNotNil(call(.init(command: .exportPDF, filename: "busy.pdf")).error)
        try await wait(document)
        let first = call(.init(command: .getOCRText, jobID: id))
        XCTAssertEqual(first.job?.state, .completed)
        XCTAssertEqual(first.ocrText?.text, "DIRECT OCR TEXT")
        XCTAssertEqual(first.ocrText?.nextPage, 2)
        XCTAssertEqual(call(.init(command: .getOCRText, jobID: id, page: 2)).ocrText?.text, "DIRECT OCR TEXT")
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: id, offset: 999)).error)
        XCTAssertEqual(try fixture.invocationCount(), 1)
        XCTAssertNil(document.pdfPreviewURL)
        XCTAssertTrue(document.hasUnexportedPages)
        document.selection = document.pages[1].id
        document.moveSelection(by: -1)
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: id)).error)
        let next = call(.init(command: .getOCRText))
        try await wait(document)
        XCTAssertNotEqual(next.job?.id, id)
        XCTAssertEqual(try fixture.invocationCount(), 2)
        document.newDocument()
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: next.job?.id)).error)
    }

    @MainActor
    func testSuggestedNameRequiresACompletedSnapshotAndUserApply() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let document = ScanDocument(defaults: defaults)
        let scanner = ScannerController()
        await document.importFiles([fixture.input])
        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: fixture.engine, exportFolder: "")
        }

        XCTAssertTrue(document.renamePDF(.init(title: "Original", options: .init(pattern: .dateThenName))))
        let originalName = document.pdfFilename
        let id = try XCTUnwrap(call(.init(command: .getOCRText)).job?.id)
        var request = ScanRequest(command: .suggestPDFName, jobID: id, filename: "Nordlicht - Rechnung 1042.pdf")
        request.client = MCPClientIdentity(name: "Codex")
        XCTAssertNotNil(call(request).error)
        try await wait(document)

        var invalid = request
        invalid.filename = "../Other.pdf"
        XCTAssertNotNil(call(invalid).error)
        XCTAssertNil(document.pdfNameSuggestion)
        XCTAssertNil(call(request).error)
        let suggestion = try XCTUnwrap(document.pdfNameSuggestion)
        XCTAssertEqual(suggestion.title, "Nordlicht - Rechnung 1042")
        XCTAssertEqual(suggestion.clientName, "Codex")
        XCTAssertEqual(document.pdfFilename, originalName)
        XCTAssertNil(call(.init(command: .status)).status?.exportJob)

        document.discardPDFNameSuggestion()
        XCTAssertEqual(document.pdfFilename, originalName)
        XCTAssertNil(document.pdfNameSuggestion)
        XCTAssertNil(call(request).error)

        var edited = document.pdfNaming
        edited.useSuggestedTitle(suggestion.title)
        XCTAssertEqual(edited.options.pattern, .dateThenName)
        edited.title = "Reviewed invoice"
        XCTAssertTrue(document.renamePDF(edited, basedOn: suggestion))
        XCTAssertNil(document.pdfNameSuggestion)
        XCTAssertTrue(document.pdfFilename.hasSuffix(" - Reviewed invoice.pdf"))

        XCTAssertNil(call(request).error)
        document.selection = document.pages[1].id
        document.moveSelection(by: -1)
        XCTAssertNil(document.pdfNameSuggestion)
        XCTAssertNotNil(call(request).error)
        XCTAssertFalse(document.renamePDF(.init(title: "Stale"), basedOn: suggestion))
        XCTAssertTrue(document.pdfFilename.hasSuffix(" - Reviewed invoice.pdf"))
    }

    @MainActor
    func testExportTextCacheAndCompressionChoices() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([fixture.input])
        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: fixture.engine, exportFolder: fixture.directory.path)
        }
        let previous = UserDefaults.standard.object(forKey: "pdfExportCompression")
        defer { UserDefaults.standard.set(previous, forKey: "pdfExportCompression") }
        UserDefaults.standard.set("strong", forKey: "pdfExportCompression")
        XCTAssertNotNil(call(.init(command: .exportPDF, filename: "invalid.pdf", compression: "invalid")).error)
        XCTAssertNil(call(.init(command: .exportPDF, filename: "default.pdf")).error)
        try await wait(document)
        XCTAssertEqual(call(.init(command: .status)).status?.exportJob?.state, .completed)
        XCTAssertEqual(call(.init(command: .getOCRText)).ocrText?.text, "DIRECT OCR TEXT")
        XCTAssertEqual(try fixture.invocationCount(), 1)
        // Explicit Balanced reuses the default export, despite a Strong UI preference.
        XCTAssertNil(call(.init(command: .exportPDF, filename: "balanced.pdf", compression: "balanced")).error)
        try await wait(document)
        XCTAssertEqual(try fixture.invocationCount(), 1)
        for profile in ["none", "light", "strong"] {
            XCTAssertNil(call(.init(command: .exportPDF, filename: "\(profile).pdf", compression: profile)).error)
            try await wait(document)
            XCTAssertEqual(call(.init(command: .status)).status?.exportJob?.state, .completed)
            XCTAssertEqual(PDFDocument(url: fixture.directory.appendingPathComponent("\(profile).pdf"))?.pageCount, 2)
            XCTAssertEqual(call(.init(command: .getOCRText)).ocrText?.text, "DIRECT OCR TEXT")
        }
        XCTAssertEqual(UserDefaults.standard.string(forKey: "pdfExportCompression"), "strong")
    }

    @MainActor
    func testEmbeddedTextRequiresNoOCREngine() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let searchable = fixture.directory.appendingPathComponent("searchable.pdf")
        let pages = try DocumentPage.pages(at: fixture.input, name: "input")
        _ = try PDFExport.write(pages: pages, to: searchable, indra: fixture.engine)
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([searchable])
        let job = document.handleMCP(.init(command: .getOCRText), scanner: scanner, indra: nil, exportFolder: "").job
        try await wait(document)
        let reply = document.handleMCP(.init(command: .getOCRText, jobID: job?.id), scanner: scanner, indra: nil, exportFolder: "")
        XCTAssertEqual(reply.job?.state, .completed)
        XCTAssertEqual(reply.ocrText?.text.trimmingCharacters(in: .whitespacesAndNewlines), "DIRECT OCR TEXT")
        XCTAssertEqual(try fixture.invocationCount(), 1)
    }

    @MainActor
    func testDirectCancellationAndFailureReleaseDocument() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.script("while true; do sleep 0.1; done")
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([fixture.input])
        func call(_ request: ScanRequest, engine: URL?) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: engine, exportFolder: "")
        }
        let id = call(.init(command: .getOCRText), engine: fixture.engine).job?.id
        document.cancelPDF()
        try await wait(document)
        XCTAssertEqual(call(.init(command: .getOCRText, jobID: id), engine: fixture.engine).job?.state, .cancelled)
        let failedID = call(.init(command: .getOCRText), engine: nil).job?.id
        try await wait(document)
        let failure = call(.init(command: .getOCRText, jobID: failedID), engine: nil)
        XCTAssertEqual(failure.job?.state, .failed)
        XCTAssertNil(failure.ocrText)
        XCTAssertFalse(document.busy)
        document.newDocument()
        XCTAssertTrue(document.pages.isEmpty)
    }

    @MainActor
    private func wait(_ document: ScanDocument) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while document.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(document.busy)
    }

    private struct Fixture {
        let directory: URL
        var input: URL { directory.appendingPathComponent("input.pdf") }
        var engine: URL { directory.appendingPathComponent("indra-ocr") }
        var invocations: URL { directory.appendingPathComponent("invocations") }
        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("scandesk-mcp-text-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            var bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
            let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &bounds, nil))
            for _ in 0..<2 { context.beginPDFPage(nil); context.fill(bounds); context.endPDFPage() }
            context.closePDF()
            try script("""
            echo run >> '\(invocations.path)'
            for file in "$@"; do
                case "$file" in
                    *.png) printf '{"file":"%s","page":0,"source":"ocr","lines":[{"text":"DIRECT OCR TEXT","box":[1,1,80,20]}]}\\n' "$file" ;;
                esac
            done
            """)
        }
        func script(_ body: String) throws {
            OCRProcessPolicy.instrumentationFiles.withLock { $0.formUnion([invocations]) }
            try ("#!/bin/sh\n" + body + "\n").write(to: engine, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.path)
        }
        func invocationCount() throws -> Int { try String(contentsOf: invocations, encoding: .utf8).split(separator: "\n").count }
        func remove() {
            OCRProcessPolicy.instrumentationFiles.withLock { signals in
                signals = signals.filter { $0.deletingLastPathComponent() != directory }
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
