import AppKit
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import XCTest
@testable import ScanDesk

final class PageFilePromiseTests: XCTestCase {
    @MainActor
    func testPromisedPDFSurvivesRemovalOfSourceAndCopiesOnlyOnePage() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("Source.pdf")
        let context = try XCTUnwrap(CGContext(source as CFURL, mediaBox: nil, nil))
        for width in [72, 144] {
            var box = CGRect(x: 0, y: 0, width: width, height: 216)
            let mediaBox = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
            context.fill(box.insetBy(dx: 5, dy: 5))
            context.endPDFPage()
        }
        context.closePDF()
        let pages = try DocumentPage.pages(at: source, name: "Source")
        let provider = try PageFilePromise(page: pages[1], number: 2, pageCount: pages.count).provider()
        try FileManager.default.removeItem(at: source)

        XCTAssertEqual(provider.fileType, (UTType.pdf.conforms(to: .data) ? UTType.pdf : .data).identifier)
        let delegate = try XCTUnwrap(provider.delegate as? PageFilePromise)
        let filename = delegate.filePromiseProvider(provider, fileNameForType: provider.fileType)
        XCTAssertEqual(filename, "Page 02.pdf")
        let target = directory.appendingPathComponent(filename)
        XCTAssertFalse(delegate.operationQueue(for: provider) === OperationQueue.main)
        delegate.filePromiseProvider(provider, writePromiseTo: target) { error in
            XCTAssertNil(error)
        }
        let originalCopy = try Data(contentsOf: target)
        let document = try XCTUnwrap(PDFDocument(url: target))
        XCTAssertEqual(document.pageCount, 1)
        XCTAssertEqual(document.page(at: 0)?.bounds(for: .mediaBox).width, 144)
        XCTAssertThrowsError(try delegate.write(to: target))
        XCTAssertEqual(try Data(contentsOf: target), originalCopy)
    }

    func testPromisedImagesPreserveOriginalFilesAndSplitMultiFrameTIFF() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = directory.appendingPathComponent("Single.png")
        let tiff = directory.appendingPathComponent("Stack.tiff")
        try writeImages(to: png, type: .png, widths: [42])
        try writeImages(to: tiff, type: .tiff, widths: [42, 75])

        let single = try XCTUnwrap(try DocumentPage.pages(at: png, name: "Single").first)
        let original = try PageFilePromise(page: single, number: 1, pageCount: 3)
        XCTAssertEqual(original.filename, "Page 01.png")
        let pngCopy = directory.appendingPathComponent(original.filename)
        try original.write(to: pngCopy)
        XCTAssertEqual(try Data(contentsOf: pngCopy), try Data(contentsOf: png))

        let frames = try DocumentPage.pages(at: tiff, name: "Stack")
        let secondFrame = try PageFilePromise(page: frames[1], number: 3, pageCount: 3)
        let tiffCopy = directory.appendingPathComponent(secondFrame.filename)
        try secondFrame.write(to: tiffCopy)
        let copied = try XCTUnwrap(CGImageSourceCreateWithURL(tiffCopy as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(copied), 1)
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(copied, 0, nil)?.width, 75)
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("scandesk-drag-qa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func writeImages(to url: URL, type: UTType, widths: [Int]) throws {
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, widths.count, nil))
        for width in widths {
            let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 60, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.fill(CGRect(x: 0, y: 0, width: width, height: 60))
            CGImageDestinationAddImage(writer, try XCTUnwrap(context.makeImage()), nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(writer))
    }
}
