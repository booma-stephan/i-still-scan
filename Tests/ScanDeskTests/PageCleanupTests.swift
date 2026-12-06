import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import ScanDeskBridge
import UniformTypeIdentifiers
import XCTest
@testable import ScanDesk

final class PageCleanupTests: XCTestCase {
    func testRotationAndCropReachPreviewAndExport() throws {
        let fixture = try Fixture()
        let input = try fixture.image("color") { context in
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 120, width: 320, height: 120))
            context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 120))
        }
        let page = try XCTUnwrap(DocumentPage.pages(at: input, name: "color").first)
        var edits = PageAdjustments()
        edits.rotate(clockwise: true)
        let rotated = try page.adjusted(edits).render(maxPixels: 320)
        XCTAssertEqual(rotated.width, 240)
        XCTAssertEqual(rotated.height, 320)
        let left = try color(at: CGPoint(x: 60, y: 150), in: rotated)
        let right = try color(at: CGPoint(x: 180, y: 150), in: rotated)
        XCTAssertGreaterThan(left[2], 240)
        XCTAssertGreaterThan(right[0], 240)

        edits.setCrop(CGRect(x: 0.5, y: 0, width: 0.5, height: 1))
        let cropped = page.adjusted(edits)
        let destination = fixture.folder.appendingPathComponent("edited.pdf")
        _ = try PDFExport.write(pages: [cropped], to: destination, indra: nil)
        let exported = try XCTUnwrap(DocumentPage.pages(at: destination, name: "edited").first)
        let rendered = try exported.render(maxPixels: 320)
        XCTAssertEqual(rendered.width, 120)
        XCTAssertGreaterThan(try color(at: CGPoint(x: 40, y: 150), in: rendered)[0], 240)
        XCTAssertLessThan(try color(at: CGPoint(x: 40, y: 150), in: rendered)[2], 15)
        XCTAssertTrue(page.adjustments.isOriginal)
    }

    func testRotationPreservesDigitalTextAndCropExcludesHiddenText() throws {
        let fixture = try Fixture()
        let original = try fixture.textPDF()
        let page = try XCTUnwrap(DocumentPage.pages(at: original, name: "input").first)
        var edit = PageAdjustments()
        edit.rotate(clockwise: true)
        let rotated = fixture.folder.appendingPathComponent("rotated.pdf")
        _ = try PDFExport.write(pages: [page.adjusted(edit)], to: rotated, indra: nil)
        XCTAssertTrue(PDFDocument(url: rotated)?.string?.contains("PRIVATE OUTSIDE CROP") == true)

        edit = PageAdjustments()
        edit.setCrop(CGRect(x: 0, y: 0.5, width: 1, height: 0.5))
        let cropped = fixture.folder.appendingPathComponent("cropped.pdf")
        _ = try PDFExport.write(pages: [page.adjusted(edit)], to: cropped, indra: nil)
        let output = try XCTUnwrap(PDFDocument(url: cropped))
        XCTAssertEqual(output.page(at: 0)?.bounds(for: .mediaBox).height, 120)
        XCTAssertFalse(output.string?.contains("PRIVATE OUTSIDE CROP") == true)
        XCTAssertThrowsError(try PDFExport.recognizeText(pages: [page.adjusted(edit)], indra: nil))
    }

    func testAutomaticCropFindsPaperEdges() throws {
        let fixture = try Fixture()
        let input = try fixture.image("paper-on-dark-surface") { context in
            context.setFillColor(gray: 0.15, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
            context.setFillColor(gray: 0.98, alpha: 1)
            context.fill(CGRect(x: 40, y: 25, width: 240, height: 190))
            context.setFillColor(gray: 0.2, alpha: 1)
            for y in stride(from: 85, through: 165, by: 13) {
                context.fill(CGRect(x: 70, y: y, width: y, height: 3))
            }
        }
        let page = try XCTUnwrap(DocumentPage.pages(at: input, name: "paper").first)
        let crop = try XCTUnwrap(PageAnalysis.crop(for: page))
        XCTAssertEqual(crop.minX, 40.0 / 320, accuracy: 0.055)
        XCTAssertEqual(crop.minY, 25.0 / 240, accuracy: 0.055)
        XCTAssertEqual(crop.width, 240.0 / 320, accuracy: 0.075)
        XCTAssertEqual(crop.height, 190.0 / 240, accuracy: 0.075)
    }

    func testAutomaticDeskewReadsTiltFromScan() throws {
        let fixture = try Fixture()
        let input = try fixture.image("tilted") { context in
            context.translateBy(x: 28, y: 58)
            context.rotate(by: 5 * .pi / 180)
            context.setFillColor(gray: 0, alpha: 1)
            let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
            for (index, text) in ["Scanned document", "Invoice statement", "Adjust this page"].enumerated() {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ]))
                context.textPosition = CGPoint(x: 0, y: index * 36)
                CTLineDraw(line, context)
            }
        }
        let page = try XCTUnwrap(DocumentPage.pages(at: input, name: "tilted").first)
        let angle = try XCTUnwrap(PageAnalysis.deskew(for: page))
        XCTAssertEqual(angle, 5, accuracy: 1.5)
    }

    @MainActor
    func testPairedBacksAreReviewedBeforeRemoval() async throws {
        let fixture = try Fixture()
        let frontOne = try fixture.marked("front-one")
        let frontTwo = try fixture.image("blank-front") { _ in }
        let backTwo = try fixture.image("blank-back") { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 115, y: 90, width: 1, height: 1))
        }
        let backOne = try fixture.marked("back-one")
        let document = ScanDocument()
        await document.importFiles([frontOne, frontTwo])
        await document.importFiles([backTwo, backOne])
        document.selection = document.pages[0].id
        document.rotateSelection(clockwise: true)
        let ids = document.pages.map(\.id)
        document.applyDuplex()
        try await waitForReview(document)

        XCTAssertEqual(document.pages.map(\.id), [ids[0], ids[3], ids[1], ids[2]])
        let review = try XCTUnwrap(document.blankReview)
        XCTAssertEqual(review.items.map(\.number), [4], "A blank front is outside the automatic back-page review.")
        XCTAssertEqual(review.items.map(\.id), [ids[2]])
        XCTAssertTrue(document.canUndoDuplex)

        document.applyBlankReview([ids[2], ids[1]])
        XCTAssertEqual(document.pages.map(\.id), [ids[0], ids[3], ids[1]])
        XCTAssertNil(document.blankReview)
        XCTAssertFalse(document.canUndoDuplex)
        XCTAssertEqual(document.pages[0].adjustments.quarterTurns, 1)
        document.undoPageEdit()
        XCTAssertTrue(document.pages[0].adjustments.isOriginal)
        XCTAssertEqual(document.pages[0].id, ids[0])
    }

    @MainActor
    func testBlankReviewWaitsForBacksAndRemembersMarkedFront() async throws {
        let fixture = try Fixture()
        let frontOne = try fixture.marked("front-one")
        let frontTwo = try fixture.image("blank-front") { _ in }
        let backTwo = try fixture.image("blank-back") { _ in }
        let backOne = try fixture.marked("back-one")
        let document = ScanDocument()
        await document.importFiles([frontOne, frontTwo])
        let ids = document.pages.map(\.id)
        document.findBlankPages()
        try await waitForReview(document)
        let before = try XCTUnwrap(document.blankReview)
        XCTAssertEqual(before.pendingDuplexIDs, [ids[1]])
        XCTAssertFalse(before.canPairDuplex)
        document.applyBlankReview([ids[1]])
        XCTAssertEqual(document.pages.map(\.id), ids, "A normal blank removal cannot break a pending duplex pass.")
        document.applyBlankReview([ids[1]], action: .reviewAfterPairing)
        XCTAssertNil(document.blankReview)
        XCTAssertEqual(document.pages.map(\.id), ids)

        await document.importFiles([backTwo, backOne])
        let backIDs = Array(document.pages.suffix(2)).map(\.id)
        document.applyDuplex()
        try await waitForReview(document)
        let review = try XCTUnwrap(document.blankReview)
        XCTAssertEqual(document.pages.map(\.id), [ids[0], backIDs[1], ids[1], backIDs[0]])
        XCTAssertEqual(review.items.map(\.number), [3, 4])
        XCTAssertEqual(review.initiallyMarked, [ids[1]], "Only the page marked earlier should be preselected.")
        XCTAssertTrue(review.pendingDuplexIDs.isEmpty)
    }

    @MainActor
    func testPairAndRemoveInterleavesBeforeDeletingTheBlankBack() async throws {
        let fixture = try Fixture()
        let first = try fixture.marked("front-one")
        let second = try fixture.marked("front-two")
        let blankBack = try fixture.image("blank-back") { _ in }
        let markedBack = try fixture.marked("marked-back")
        let document = ScanDocument()
        await document.importFiles([first, second])
        await document.importFiles([blankBack, markedBack])
        let ids = document.pages.map(\.id)
        document.findBlankPages()
        try await waitForReview(document)
        let review = try XCTUnwrap(document.blankReview)
        XCTAssertEqual(review.pendingDuplexIDs, [ids[2]])
        XCTAssertTrue(review.canPairDuplex)
        document.applyBlankReview([ids[2]], action: .pairAndRemove)
        XCTAssertEqual(document.pages.map(\.id), [ids[0], ids[3], ids[1]])
        XCTAssertNil(document.blankReview)
    }

    @MainActor
    func testConfirmedSimplexRemovalDisablesPairingOfTheIncompletePass() async throws {
        let fixture = try Fixture()
        let content = try fixture.marked("content")
        let blank = try fixture.image("blank") { _ in }
        let document = ScanDocument()
        await document.importFiles([content, blank])
        document.findBlankPages()
        try await waitForReview(document)
        let review = try XCTUnwrap(document.blankReview)
        document.applyBlankReview(Set(review.items.map(\.id)), action: .removeWithoutPairing)
        XCTAssertEqual(document.pages.count, 1)
        await document.importFiles([content])
        XCTAssertFalse(document.canApplyDuplex, "The remaining page of a shortened simplex pass is ineligible for pairing.")
    }

    @MainActor
    func testEditInvalidatesOCRAndSavedStateAndDuplexUndoKeepsEdits() async throws {
        let fixture = try Fixture()
        let input = try fixture.textPDF()
        let document = ScanDocument()
        let scanner = ScannerController()
        await document.importFiles([input, input])
        await document.importFiles([input, input])
        let ids = document.pages.map(\.id)
        document.applyDuplex()
        try await waitForReview(document)
        XCTAssertNil(document.blankReview)
        document.selection = ids[3]
        document.rotateSelection(clockwise: false)
        XCTAssertTrue(document.canUndoDuplex)
        document.applyDuplex()
        XCTAssertEqual(document.pages.map(\.id), ids)
        XCTAssertEqual(document.pages[3].adjustments.quarterTurns, 3)

        func call(_ request: ScanRequest) -> ScanReply {
            document.handleMCP(request, scanner: scanner, indra: nil, exportFolder: fixture.folder.path)
        }
        let textJob = try XCTUnwrap(call(.init(command: .getOCRText)).job)
        try await waitForReview(document)
        XCTAssertEqual(call(.init(command: .getOCRText, jobID: textJob.id)).job?.state, .completed)
        XCTAssertNotNil(call(.init(command: .exportPDF, filename: "saved.pdf", searchable: false)).job)
        try await waitForReview(document)
        XCTAssertFalse(document.hasUnexportedPages)
        document.rotateSelection(clockwise: true)
        XCTAssertTrue(document.hasUnexportedPages)
        XCTAssertNotNil(call(.init(command: .getOCRText, jobID: textJob.id)).error)
        document.undoPageEdit()
        XCTAssertFalse(document.hasUnexportedPages)
    }

    @MainActor
    private func waitForReview(_ document: ScanDocument) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while document.busy, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(document.busy)
    }

    private func color(at point: CGPoint, in image: CGImage) throws -> [UInt8] {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(origin: point, size: CGSize(width: 1, height: 1))))
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try XCTUnwrap(context.data)
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 3))
    }

    private final class Fixture {
        let folder: URL

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        func image(_ name: String, draw: (CGContext) -> Void) throws -> URL {
            let url = folder.appendingPathComponent(name + ".png")
            let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
            draw(context)
            let bitmap = try XCTUnwrap(context.makeImage())
            let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(writer, bitmap, nil)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            return url
        }

        func marked(_ name: String) throws -> URL {
            try image(name) { context in
                context.setFillColor(gray: 0.8, alpha: 1)
                context.fill(CGRect(x: 40, y: 55, width: 90, height: 3))
            }
        }

        func textPDF() throws -> URL {
            let url = folder.appendingPathComponent("input.pdf")
            var size = CGRect(x: 0, y: 0, width: 320, height: 240)
            let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &size, nil))
            context.beginPDFPage(nil)
            let font = CTFontCreateWithName("Helvetica" as CFString, 15, nil)
            for (text, y) in [("VISIBLE TEXT", 180.0), ("PRIVATE OUTSIDE CROP", 60.0)] {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font
                ]))
                context.textPosition = CGPoint(x: 20, y: y)
                CTLineDraw(line, context)
            }
            context.endPDFPage()
            context.closePDF()
            return url
        }
    }
}
