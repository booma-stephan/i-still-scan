import CoreGraphics
import CoreText
import PDFKit
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class RedactionTests: XCTestCase {
    func testRedactedCopyRebuildsPixelsAndTextAndDropsSourceMetadata() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var pages = try DocumentPage.pages(at: fixture.source, name: "Fixture")
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: fixture.source)?.page(at: 0)?.string).contains(Fixture.secret))
        pages[0].markup.append(try XCTUnwrap(PageMarkup.redaction(
            in: CGRect(x: 0.08, y: 0.18, width: 0.79, height: 0.25), basis: pages[0].adjustments
        )))
        let preview = fixture.directory.appendingPathComponent("preview.pdf")
        let output = fixture.directory.appendingPathComponent("redacted.pdf")
        let unsanitized = Dictionary(uniqueKeysWithValues: pages.map {
            ($0.version, PDFExport.PageRecognition(embeddedText: "UNSANITIZED CACHED TEXT"))
        })
        let result = try PDFExport.write(pages: pages, to: output, indra: fixture.engine, compression: .balanced,
                                         flattenMarkup: false, previewAt: preview, reusingPages: unsanitized)
        XCTAssertEqual(result.textPages, [Fixture.publicText, Fixture.publicText + "\n" + Fixture.secret])

        let pdf = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertEqual(pdf.pageCount, 2)
        XCTAssertFalse((pdf.page(at: 0)?.string ?? "").contains(Fixture.secret))
        XCTAssertTrue((pdf.page(at: 0)?.string ?? "").contains(Fixture.publicText))
        XCTAssertNotEqual(pdf.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String, Fixture.secret)
        XCTAssertTrue(pdf.page(at: 1)?.annotations.isEmpty == true)
        XCTAssertTrue(PDFDocument(url: preview)?.page(at: 0)?.string?.isEmpty != false)
        for file in [preview, output] {
            let first = try XCTUnwrap(DocumentPage.pages(at: file, name: "Copy").first)
            let image = try first.render(maxPixels: 320)
            XCTAssertLessThan(try brightness(image, x: 120, y: 60), 20)
            XCTAssertGreaterThan(try brightness(image, x: 120, y: 110), 230)
        }

        let promise = try PageFilePromise(page: pages[0], number: 1, pageCount: 2)
        XCTAssertEqual(promise.filename, "Page 01 - Redacted.pdf")
        let drop = fixture.directory.appendingPathComponent(promise.filename)
        try promise.write(to: drop)
        let dropped = try XCTUnwrap(PDFDocument(url: drop))
        XCTAssertTrue(dropped.page(at: 0)?.string?.isEmpty != false)
        XCTAssertLessThan(try brightness(DocumentPage.pages(at: drop, name: "Drop")[0].render(maxPixels: 320), x: 120, y: 60), 20)
    }

    func testPartiallyCroppedRedactionStillMasksTheVisibleAreaAfterRotation() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var page = try XCTUnwrap(DocumentPage.pages(at: fixture.source, name: "Fixture").first)
        page.markup.append(try XCTUnwrap(PageMarkup.redaction(
            in: CGRect(x: 0.08, y: 0.18, width: 0.79, height: 0.25), basis: page.adjustments
        )))
        page.adjustments.setCrop(CGRect(x: 0.15, y: 0, width: 0.85, height: 1))
        page.adjustments.rotate(clockwise: true)
        let copy = fixture.directory.appendingPathComponent("rotated.pdf")
        _ = try PDFExport.write(pages: [page], to: copy, indra: nil)
        let exported = try XCTUnwrap(DocumentPage.pages(at: copy, name: "Copy").first)
        let image = try exported.render(maxPixels: 272)
        XCTAssertLessThan(try brightness(image, x: 180, y: 72), 20)
        XCTAssertGreaterThan(try brightness(image, x: 130, y: 72), 230)
    }

    @MainActor
    func testMCPRedactionSearchRequiresReviewBeforeOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([fixture.source])
        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: nil, exportFolder: fixture.directory.path)
        }

        let read = try XCTUnwrap(call(.init(command: .getOCRText)).job)
        try await wait(document)
        XCTAssertTrue(try XCTUnwrap(call(.init(command: .getOCRText, jobID: read.id)).ocrText?.text).contains(Fixture.secret))
        var request = ScanRequest(command: .suggestRedactions, jobID: read.id)
        request.client = MCPClientIdentity(name: "Codex")
        request.redactionTargets = [.init(page: 1, text: "PRIVATE CODE"), .init(page: 2, text: "ABSENT TEST PHRASE")]
        let search = try XCTUnwrap(call(request).job)
        try await wait(document)
        let review = try XCTUnwrap(document.redactionReview)
        let before = document.pages.map(\.version)
        document.moveSelection(by: 1)
        document.rotateSelection(clockwise: true)
        document.removeSelection()
        await document.importFiles([fixture.source])
        document.newDocument()
        XCTAssertEqual(document.pages.map(\.version), before)
        XCTAssertEqual(document.redactionReview?.id, review.id)
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: read.id)).error)
        XCTAssertNotNil(call(.init(command: .pairDuplex)).error)
        XCTAssertEqual(review.clientName, "Codex")
        XCTAssertEqual(review.unmatched, [.init(page: 2, text: "ABSENT TEST PHRASE")])
        XCTAssertEqual(review.items.map(\.pageNumber), [1])
        XCTAssertFalse(document.hasRedactions)
        XCTAssertNotNil(call(.init(command: .exportPDF, filename: "before-review.pdf", searchable: false)).error)
        let prematureShare = await document.prepareSharedPDF(searchable: false, indra: nil)
        XCTAssertNil(prematureShare)
        XCTAssertEqual(call(.init(command: .suggestRedactions, jobID: search.id)).job?.state, .completed)

        document.applyRedactionReview(Set(review.items.map(\.id)))
        XCTAssertTrue(document.hasRedactions)
        XCTAssertNil(document.redactionReview)
        XCTAssertTrue(document.pdfFilename.hasSuffix(" - Redacted.pdf"))
        XCTAssertNotNil(call(request).error)
        let shared = await document.prepareSharedPDF(searchable: false, indra: nil)
        let attachment = try XCTUnwrap(shared)
        let output = try XCTUnwrap(PDFDocument(url: attachment))
        XCTAssertTrue(output.page(at: 0)?.string?.isEmpty != false)
        let page = try XCTUnwrap(DocumentPage.pages(at: attachment, name: "Share").first)
        let item = try XCTUnwrap(review.items.first)
        XCTAssertLessThan(try brightness(page.render(maxPixels: 320), x: Int(item.rect.midX * 320),
                                         y: Int(item.rect.midY * 240)), 20)

        document.undoPageEdit()
        XCTAssertFalse(document.hasRedactions)
    }

    @MainActor
    private func wait(_ document: ScanDocument) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while document.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(document.busy)
    }

    private func brightness(_ image: CGImage, x: Int, y: Int) throws -> UInt8 {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var sample: UInt8 = 0
        try withUnsafeMutablePointer(to: &sample) { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return sample
    }

    private struct Fixture {
        static let secret = "PRIVATE CODE ALPHA123"
        static let publicText = "PUBLIC DOCUMENT HEADING"
        let directory: URL
        var source: URL { directory.appendingPathComponent("source.pdf") }
        var engine: URL { directory.appendingPathComponent("indra-ocr") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("scandesk-redaction-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            var box = CGRect(x: 0, y: 0, width: 320, height: 240)
            let context = try XCTUnwrap(CGContext(source as CFURL, mediaBox: &box, [kCGPDFContextTitle: Self.secret] as CFDictionary))
            let font = CTFontCreateWithName("Helvetica" as CFString, 17, nil)
            for _ in 0..<2 {
                context.beginPDFPage(nil)
                for (text, baseline) in [(Self.secret, 163.0), (Self.publicText, 73.0)] {
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font
                    ]))
                    context.textPosition = CGPoint(x: 36, y: baseline)
                    CTLineDraw(line, context)
                }
                context.endPDFPage()
            }
            context.closePDF()
            let pdf = try XCTUnwrap(PDFDocument(url: source))
            let note = PDFAnnotation(bounds: CGRect(x: 20, y: 100, width: 20, height: 20), forType: .text, withProperties: nil)
            note.contents = Self.secret
            pdf.page(at: 1)?.addAnnotation(note)
            XCTAssertTrue(pdf.write(to: source))
            let command = """
            #!/bin/sh
            for path in "$@"; do
                case "$path" in
                    *.png) printf '{"file":"%s","page":0,"source":"ocr","lines":[{"text":"\(Self.publicText)","box":[150,640,1000,725]},{"text":"\(Self.secret)","box":[150,245,960,330]}]}\\n' "$path" ;;
                esac
            done
            """
            try command.write(to: engine, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engine.path)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }
}
