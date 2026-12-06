import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class PageMarkupTests: XCTestCase {
    func testPDFKeepsSearchableAddedTextClickableNoteAndVisibleSignature() throws {
        let fixture = try Fixture()
        let input = try fixture.page()
        let point = CGPoint(x: 0.1, y: 0.1)
        let text = PageMarkup(content: .text(.init(text: "ENTRY ADDED\nSecond line", size: 14, ink: .blue)),
                              at: point, basis: input.adjustments)
        let note = PageMarkup(content: .note("Check the attached invoice."), at: CGPoint(x: 0.8, y: 0.1),
                              basis: input.adjustments)
        let signature = try XCTUnwrap(PageMarkup.Signature(drawing: [[
            .init(x: 0, y: 0), .init(x: 45, y: 22), .init(x: 90, y: 0)
        ]]))
        let signatureMark = PageMarkup(content: .signature(signature), at: CGPoint(x: 0.2, y: 0.72),
                                       basis: input.adjustments, width: 0.5)
        var page = input
        page.markup = [text, note, signatureMark]
        let destination = fixture.folder.appendingPathComponent("marked.pdf")
        _ = try PDFExport.write(pages: [page], to: destination, indra: nil, compression: .balanced)

        let pdf = try XCTUnwrap(PDFDocument(url: destination))
        let output = try XCTUnwrap(pdf.page(at: 0))
        XCTAssertTrue(output.string?.contains("ENTRY ADDED") == true)
        XCTAssertTrue(output.string?.contains("Second line") == true)
        XCTAssertFalse(output.string?.contains("Check the attached invoice.") == true)
        XCTAssertEqual(output.annotations.filter { $0.type == "Text" }.map(\.contents), ["Check the attached invoice."])
        let reopened = try XCTUnwrap(DocumentPage.pages(at: destination, name: "Reopened").first)
        XCTAssertEqual(reopened.markup.map(\.content), [.note("Check the attached invoice.")])

        var removedNote = reopened
        removedNote.markup = []
        let promise = try PageFilePromise(page: removedNote, number: 1, pageCount: 1)
        let dragged = fixture.folder.appendingPathComponent("dragged.pdf")
        try promise.write(to: dragged)
        let draggedPage = try XCTUnwrap(PDFDocument(url: dragged)?.page(at: 0))
        XCTAssertTrue(draggedPage.annotations.isEmpty)
        XCTAssertTrue(draggedPage.string?.contains("ENTRY ADDED") == true)

        let image = try reopened.render(maxPixels: 320)
        let lowerHalf = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 150, width: 320, height: 85)))
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 85, bitsPerComponent: 8,
                                              bytesPerRow: 320, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(lowerHalf, in: CGRect(x: 0, y: 0, width: 320, height: 85))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertGreaterThan((0..<(context.bytesPerRow * 85)).filter { pixels[$0] < 100 }.count, 50)
    }

    @MainActor
    func testInlineMarkupCommitsWhenChangingPagesAndBeforeExport() async throws {
        let fixture = try Fixture()
        let input = try fixture.page()
        let document = ScanDocument()
        await document.importFiles([input.file, input.file])
        let first = document.pages[0]
        let second = document.pages[1]

        document.beginMarkup()
        let firstSession = try XCTUnwrap(document.inlineMarkup)
        await firstSession.loadPreview()
        firstSession.choose(.text)
        firstSession.place(at: CGPoint(x: 0.1, y: 0.2))
        let textID = try XCTUnwrap(firstSession.editing)
        firstSession.update(textID) { $0.content = .text(.init(text: "INLINE TEXT")) }

        document.selectWorkspacePages([second.id], primary: second.id)
        XCTAssertEqual(document.pages[0].markup.first?.content, .text(.init(text: "INLINE TEXT")))
        let secondSession = try XCTUnwrap(document.inlineMarkup)
        XCTAssertEqual(secondSession.page.id, second.id)
        await secondSession.loadPreview()
        secondSession.choose(.note)
        secondSession.place(at: CGPoint(x: 0.3, y: 0.4))
        let noteID = try XCTUnwrap(secondSession.editing)
        secondSession.update(noteID) { $0.content = .note("Edited on page two") }

        let request = ScanRequest(command: .exportPDF, filename: "pending.pdf", searchable: false)
        XCTAssertNotNil(document.handleMCP(request, scanner: ScannerController(), indra: nil,
                                           exportFolder: fixture.folder.path).error)
        XCTAssertTrue(document.finishMarkup())
        XCTAssertNil(document.inlineMarkup)
        let destination = fixture.folder.appendingPathComponent("inline.pdf")
        _ = await document.exportPDF(to: destination, searchable: false, indra: nil, compression: .balanced)
        let pdf = try XCTUnwrap(PDFDocument(url: destination))
        XCTAssertTrue(pdf.page(at: 0)?.string?.contains("INLINE TEXT") == true)
        XCTAssertEqual(pdf.page(at: 1)?.annotations.first { $0.type == "Text" }?.contents, "Edited on page two")
    }

    @MainActor
    func testSavedSignatureCanBeReloadedReplacedAndRemoved() throws {
        let fixture = try Fixture()
        let folder = fixture.folder.appendingPathComponent("Saved Signature")
        let store = SavedSignatureStore(folder: folder)
        XCTAssertNil(store.loadError)
        let drawing = try testSignature()
        try store.save(drawing)
        XCTAssertEqual(SavedSignatureStore(folder: folder).signature, drawing)
        let file = folder.appendingPathComponent("signature.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let bitmap = try bitmapSignature()
        try store.save(bitmap)
        XCTAssertEqual(SavedSignatureStore(folder: folder).signature, bitmap)
        try store.remove()
        XCTAssertNil(store.signature)
        XCTAssertNil(SavedSignatureStore(folder: folder).signature)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    func testExportsEditableAnnotationsAndFlattensTheSamePageOnRequest() async throws {
        let fixture = try Fixture()
        let source = try fixture.page()
        let document = ScanDocument()
        await document.importFiles([source.file])
        let page = try XCTUnwrap(document.pages.first)
        let text = PageMarkup(content: .text(.init(text: "EDITABLE TEXT", size: 14, ink: .blue)),
                              at: CGPoint(x: 0.1, y: 0.1), basis: page.adjustments)
        let note = PageMarkup(content: .note("Keep this comment"), at: CGPoint(x: 0.85, y: 0.1), basis: page.adjustments)
        let drawing = PageMarkup(content: .signature(try testSignature()), at: CGPoint(x: 0.1, y: 0.35),
                                 basis: page.adjustments, width: 0.35)
        let image = PageMarkup(content: .signature(try bitmapSignature()), at: CGPoint(x: 0.5, y: 0.63),
                               basis: page.adjustments, width: 0.35)
        XCTAssertTrue(document.editPageMarkup(page.version, markup: [text, note, drawing, image]))

        let editable = fixture.folder.appendingPathComponent("editable.pdf")
        _ = await document.exportPDF(to: editable, searchable: false, indra: nil,
                                     compression: .balanced, flattenMarkup: false)
        let preview = try XCTUnwrap(document.pdfPreviewURL)
        let editablePDF = try XCTUnwrap(PDFDocument(url: editable))
        let editablePage = try XCTUnwrap(editablePDF.page(at: 0))
        let editableText = try XCTUnwrap(editablePage.annotations.first { $0.type == "FreeText" })
        XCTAssertEqual(editableText.contents, "EDITABLE TEXT")
        XCTAssertTrue(editableText.hasAppearanceStream)
        let stamps = editablePage.annotations.filter { $0.type == "Stamp" }
        XCTAssertEqual(stamps.count, 2)
        XCTAssertTrue(stamps.allSatisfy { $0.hasAppearanceStream && PageMarkupLayout.isSignatureStamp($0) })
        XCTAssertEqual(editablePage.annotations.first { $0.type == "Text" }?.contents, "Keep this comment")
        XCTAssertFalse(editablePage.string?.contains("EDITABLE TEXT") == true, "Editable text must not be duplicated under the annotation.")

        let reopened = try XCTUnwrap(DocumentPage.pages(at: editable, name: "Reopened").first)
        XCTAssertEqual(reopened.markup.map(\.content.title), ["Text", "Sticky Note", "Signature", "Signature"])
        guard case .signature(let recovered) = reopened.markup.last?.content,
              case .bitmap(let png) = recovered.artwork else { return XCTFail("Imported signature image is missing") }
        XCTAssertTrue(signatureHasRedPixels(png), "The editable stamp appearance should survive import.")

        let flattened = fixture.folder.appendingPathComponent("flattened.pdf")
        _ = await document.exportPDF(to: flattened, searchable: false, indra: nil, compression: .balanced)
        XCTAssertNotEqual(document.pdfPreviewURL, preview, "The flattened PDF must not reuse the editable cache.")
        let flattenedPDF = try XCTUnwrap(PDFDocument(url: flattened))
        let flattenedPage = try XCTUnwrap(flattenedPDF.page(at: 0))
        assertOnlyCommentAnnotations(flattenedPage)
        XCTAssertTrue(flattenedPage.string?.contains("EDITABLE TEXT") == true)

        let flattenedAgain = fixture.folder.appendingPathComponent("flattened from imported.pdf")
        _ = try PDFExport.write(pages: [reopened], to: flattenedAgain, indra: nil)
        let reimportedPDF = try XCTUnwrap(PDFDocument(url: flattenedAgain))
        assertOnlyCommentAnnotations(try XCTUnwrap(reimportedPDF.page(at: 0)))
        XCTAssertTrue(reimportedPDF.string?.contains("EDITABLE TEXT") == true)

        let mcpOutput = fixture.folder.appendingPathComponent("mcp editable.pdf")
        let scanner = ScannerController()
        let reply = document.handleMCP(.init(command: .exportPDF, filename: mcpOutput.lastPathComponent,
                                             searchable: false, flattenMarkup: false), scanner: scanner,
                                       indra: nil, exportFolder: fixture.folder.path)
        XCTAssertNotNil(reply.job)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while document.exporting && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let mcpPDF = try XCTUnwrap(PDFDocument(url: mcpOutput))
        XCTAssertEqual(mcpPDF.page(at: 0)?.annotations.filter { $0.type == "Stamp" }.count, 2)
    }

    private func assertOnlyCommentAnnotations(_ page: PDFPage, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(page.annotations.filter { $0.type == "Text" }.map(\.contents), ["Keep this comment"],
                       file: file, line: line)
        XCTAssertTrue(page.annotations.allSatisfy { $0.type == "Text" || $0.type == "Popup" },
                      file: file, line: line)
    }

    private func testSignature() throws -> PageMarkup.Signature {
        try XCTUnwrap(PageMarkup.Signature(drawing: [[
            .init(x: 0, y: 0), .init(x: 45, y: 22), .init(x: 90, y: 0)
        ]]))
    }

    private func bitmapSignature() throws -> PageMarkup.Signature {
        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 10, y: 8, width: 60, height: 7))
        let image = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(PageMarkup.Signature(bitmap: image))
    }

    private func signatureHasRedPixels(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: 80, height: 24, bitsPerComponent: 8, bytesPerRow: 320,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        let bounds = CGRect(x: 0, y: 0, width: 80, height: 24)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        return (0..<(80 * 24)).contains { index in
            let offset = index * 4
            return pixels[offset] > 170 && pixels[offset + 1] < 80 && pixels[offset + 2] < 80
        }
    }

    func testMarkedTextFollowsRotationAndIsExcludedOutsideCrop() throws {
        let fixture = try Fixture()
        let original = try fixture.page()
        let note = PageMarkup(content: .note("Follows paper"), at: CGPoint(x: 0.1, y: 0.1), basis: original.adjustments)
        let bounds = try original.markupLayout().placement(for: note).outputBounds
        XCTAssertEqual(bounds.minX, 32, accuracy: 0.01)
        XCTAssertEqual(bounds.maxY, 216, accuracy: 0.01)

        var rotated = original.adjustments
        rotated.rotate(clockwise: true)
        let rotatedBounds = try original.adjusted(rotated).markupLayout().placement(for: note).outputBounds
        XCTAssertEqual(rotatedBounds.minX, bounds.minY, accuracy: 0.01)
        XCTAssertEqual(rotatedBounds.maxY, 320 - bounds.minX, accuracy: 0.01)

        var cropped = original.adjustments
        cropped.setCrop(CGRect(x: 0, y: 0, width: 1, height: 0.5))
        var page = original.adjusted(cropped)
        page.markup = [
            note,
            PageMarkup(content: .text(.init(text: "OUTSIDE CROP")), at: CGPoint(x: 0.1, y: 0.1), basis: original.adjustments),
            PageMarkup(content: .text(.init(text: "INSIDE CROP")), at: CGPoint(x: 0.1, y: 0.8), basis: original.adjustments)
        ]
        let destination = fixture.folder.appendingPathComponent("cropped.pdf")
        _ = try PDFExport.write(pages: [page], to: destination, indra: nil)
        let output = try XCTUnwrap(PDFDocument(url: destination)?.page(at: 0))
        XCTAssertTrue(output.annotations.isEmpty)
        XCTAssertFalse(output.string?.contains("OUTSIDE CROP") == true)
        XCTAssertTrue(output.string?.contains("INSIDE CROP") == true)
    }

    @MainActor
    func testMarkupFlowsThroughSelectionSharingAndUndo() async throws {
        let fixture = try Fixture()
        let source = try fixture.page()
        let document = ScanDocument()
        await document.importFiles([source.file, source.file])
        let first = fixture.folder.appendingPathComponent("baseline.pdf")
        _ = await document.exportPDF(to: first, searchable: false, indra: nil, compression: .none)
        XCTAssertFalse(document.hasUnexportedPages)

        let page = document.pages[1]
        let text = PageMarkup(content: .text(.init(text: "SELECTED PAGE TEXT")), at: CGPoint(x: 0.1, y: 0.2),
                              basis: page.adjustments)
        let note = PageMarkup(content: .note("Selected note"), at: CGPoint(x: 0.65, y: 0.2), basis: page.adjustments)
        XCTAssertTrue(document.editPageMarkup(page.version, markup: [text, note]))
        XCTAssertTrue(document.hasUnexportedPages)
        XCTAssertNil(document.pdfPreviewURL)
        let selected = fixture.folder.appendingPathComponent("selected.pdf")
        _ = await document.exportPDF(to: selected, searchable: false, indra: nil,
                                     compression: .balanced, selectedPageIDs: [page.id])
        let selection = try XCTUnwrap(PDFDocument(url: selected))
        XCTAssertEqual(selection.pageCount, 1)
        XCTAssertEqual(pdfWords(selection.string), ["SELECTED", "PAGE", "TEXT"])
        XCTAssertEqual(selection.page(at: 0)?.annotations.first?.contents, "Selected note")
        let attachment = await document.prepareSharedPDF(searchable: false, indra: nil)
        let shared = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(attachment)))
        XCTAssertEqual(shared.pageCount, 2)
        XCTAssertEqual(pdfWords(shared.page(at: 1)?.string), ["SELECTED", "PAGE", "TEXT"])
        XCTAssertTrue(shared.page(at: 0)?.annotations.isEmpty == true)
        XCTAssertEqual(shared.page(at: 1)?.annotations.first?.contents, "Selected note")

        document.undoPageEdit()
        XCTAssertTrue(document.pages[1].markup.isEmpty)
        XCTAssertFalse(document.hasUnexportedPages)
        XCTAssertTrue(pdfWords(PDFDocument(url: first)?.string).isEmpty)
    }

    private func pdfWords(_ text: String?) -> [String] {
        (text ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private final class Fixture {
        let folder: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func page() throws -> DocumentPage {
            let input = folder.appendingPathComponent("source.pdf")
            var bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
            let context = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &bounds, nil))
            context.beginPDFPage(nil)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.endPDFPage()
            context.closePDF()
            return try XCTUnwrap(DocumentPage.pages(at: input, name: "Source").first)
        }
    }
}
