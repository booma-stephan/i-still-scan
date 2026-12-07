import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
import XCTest
@testable import ScanDesk

final class PDFExportTests: XCTestCase {
    func testOCRSpansBatchesAndRetainsDocumentOrder() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installIndraScript(Self.indraResponse(text: "BATCH TEXT"))
        let pages = try (1...19).map { try fixture.makeImage(width: 320 + $0, height: 240, textured: false) }
        var counts: [Int] = []
        let result = try PDFExport.write(pages: pages, to: fixture.destination, indra: fixture.executable) { progress in
            if case let .recognizing(completed, total) = progress {
                XCTAssertEqual(total, 19)
                counts.append(completed)
            }
        }
        XCTAssertEqual(result.ocrPages, 19)
        XCTAssertEqual(counts.last, 19)
        XCTAssertEqual(counts, counts.sorted())
        let output = try XCTUnwrap(PDFDocument(url: fixture.destination))
        XCTAssertEqual(output.pageCount, 19)
        for index in pages.indices {
            let page = try XCTUnwrap(output.page(at: index))
            XCTAssertTrue(page.string?.contains("BATCH TEXT") == true)
            XCTAssertEqual(page.bounds(for: .mediaBox).width, try pages[index].sheet().size.width, accuracy: 0.01)
        }
    }

    func testOCRInactivityTimeoutRestartsAfterEachCompletedPage() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installIndraScript("""
        for file in "$@"; do
            case "$file" in
                *.png)
                    sleep 0.4
                    printf '{"file":"%s","page":0,"source":"ocr","lines":[]}\n' "$file"
                    ;;
            esac
        done
        """)
        let result = try PDFExport.write(pages: fixture.pages, to: fixture.destination,
                                         indra: fixture.executable, ocrInactivityTimeout: 0.7)
        XCTAssertEqual(result.ocrPages, 2)
        XCTAssertEqual(PDFDocument(url: fixture.destination)?.pageCount, 2)
    }

    func testPreviewAndPageProgressArriveBeforeTheDestinationChanges() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let receipt = fixture.directory.appendingPathComponent("first-page-received")
        _ = OCRProcessPolicy.instrumentationFiles.withLock { $0.insert(receipt) }
        try fixture.installIndraScript("""
        first=yes
        for file in "$@"; do
            case "$file" in
                *.png)
                    printf '{"file":"%s","page":0,"source":"ocr","lines":[{"text":"OCR READY","box":[12,12,215,56]}]}\n' "$file"
                    if [ "$first" = yes ]; then
                        i=0
                        until [ -f "\(receipt.path)" ]; do
                            i=$((i + 1))
                            [ "$i" -lt 100 ] || exit 9
                            sleep 0.05
                        done
                        first=no
                    fi
                    ;;
            esac
        done
        """)

        var updates: [String] = []
        let result = try PDFExport.write(
            pages: fixture.pages, to: fixture.destination, indra: fixture.executable, previewAt: fixture.preview
        ) { progress in
            XCTAssertEqual(try? Data(contentsOf: fixture.destination), fixture.previousContents)
            switch progress {
            case .preparingPreview:
                updates.append("preparing preview")
            case .previewReady(let url):
                updates.append("preview ready")
                XCTAssertEqual(url, fixture.preview)
                XCTAssertEqual(PDFDocument(url: url)?.pageCount, 2)
            case .preparingOCR:
                updates.append("preparing OCR")
            case .recognizing(let completed, let total):
                updates.append("\(completed)/\(total)")
                if completed == 1 {
                    do { try Data().write(to: receipt) } catch { XCTFail("Could not acknowledge OCR progress: \(error)") }
                }
            case .compressingPDF:
                XCTFail("This export did not request compression.")
            case .savingPDF:
                updates.append("saving")
            }
        }

        XCTAssertEqual(updates, ["preparing preview", "preview ready", "preparing OCR", "0/2", "1/2", "2/2", "saving"])
        XCTAssertEqual(result.ocrPages, 2)
        XCTAssertEqual(result.recognizedLines, 2)
        let saved = try XCTUnwrap(PDFDocument(url: fixture.destination))
        XCTAssertTrue(saved.page(at: 0)?.string?.contains("OCR READY") == true)
        XCTAssertTrue(saved.page(at: 1)?.string?.contains("OCR READY") == true)
    }

    func testOCRFailureLeavesThePreviewAndPreviousDestinationAvailable() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.installIndraScript("printf 'OCR failed intentionally\n' >&2\nexit 9")

        XCTAssertThrowsError(try PDFExport.write(
            pages: fixture.pages, to: fixture.destination, indra: fixture.executable, previewAt: fixture.preview
        ))
        XCTAssertEqual(PDFDocument(url: fixture.preview)?.pageCount, 2)
        XCTAssertEqual(try Data(contentsOf: fixture.destination), fixture.previousContents)
    }

    func testCompressionReducesImagesAndPreservesExistingAndNewSearchText() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let scan = try fixture.makeImage(width: 1_800, height: 2_400, textured: true)
        try fixture.installIndraScript(Self.indraResponse(text: "EXISTING TEXT"))
        let searchable = fixture.directory.appendingPathComponent("Searchable scan.pdf")
        _ = try PDFExport.write(pages: [scan], to: searchable, indra: fixture.executable)
        let imported = try DocumentPage.pages(at: searchable, name: "Searchable scan")
        try fixture.installIndraScript(Self.indraResponse(text: "NEW OCR TEXT"))

        var sizes: [Int64] = []
        let expectedRasterLimits: [PDFExport.Compression: CGSize] = [
            .none: CGSize(width: 1_800, height: 2_400),
            .light: CGSize(width: 1_440, height: 1_920),
            .balanced: CGSize(width: 900, height: 1_200),
            .strong: CGSize(width: 660, height: 880)
        ]
        for compression in PDFExport.Compression.allCases {
            let result = try PDFExport.write(
                pages: imported + [scan], to: fixture.destination, indra: fixture.executable,
                compression: compression, previewAt: fixture.preview
            )
            sizes.append(result.fileSize)
            XCTAssertEqual(result.fileSize, Int64(try Data(contentsOf: fixture.destination).count))
            XCTAssertEqual(result.recognizedLines, 1)
            XCTAssertEqual(result.ocrPages, 1)

            let pdf = try XCTUnwrap(PDFDocument(url: fixture.destination))
            XCTAssertEqual(pdf.pageCount, 2)
            for (index, text) in ["EXISTING TEXT", "NEW OCR TEXT"].enumerated() {
                let page = try XCTUnwrap(pdf.page(at: index))
                XCTAssertEqual(page.string?.trimmingCharacters(in: .whitespacesAndNewlines), text)
                XCTAssertEqual(page.bounds(for: .mediaBox).size, CGSize(width: 432, height: 576))
            }
            let scanPage = try XCTUnwrap(pdf.page(at: 1)?.pageRef)
            let raster = try rasterDimensions(in: scanPage)
            let limit = try XCTUnwrap(expectedRasterLimits[compression])
            XCTAssertLessThanOrEqual(raster.width, limit.width)
            XCTAssertLessThanOrEqual(raster.height, limit.height)
        }
        XCTAssertTrue(zip(sizes, sizes.dropFirst()).allSatisfy { $0 > $1 }, "\(sizes)")
    }

    private func rasterDimensions(in page: CGPDFPage) throws -> CGSize {
        let dictionary = try XCTUnwrap(page.dictionary)
        var resources: CGPDFDictionaryRef?
        var objects: CGPDFDictionaryRef?
        XCTAssertTrue(CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources))
        XCTAssertTrue(CGPDFDictionaryGetDictionary(try XCTUnwrap(resources), "XObject", &objects))
        var size: CGSize?
        CGPDFDictionaryApplyBlock(try XCTUnwrap(objects), { _, object, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let image = CGPDFStreamGetDictionary(stream) else { return true }
            var width = 0
            var height = 0
            guard CGPDFDictionaryGetInteger(image, "Width", &width),
                  CGPDFDictionaryGetInteger(image, "Height", &height) else { return true }
            size = CGSize(width: width, height: height)
            return false
        }, nil)
        return try XCTUnwrap(size)
    }

    func testCompressionKeepsASmallerStandardExport() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let blank = try fixture.makeImage(width: 600, height: 800, textured: false, dpi: 72)
        let standard = try PDFExport.write(pages: [blank], to: fixture.destination, indra: nil)

        let compressed = try PDFExport.write(
            pages: [blank], to: fixture.destination, indra: nil, compression: .strong
        )
        XCTAssertEqual(compressed.fileSize, standard.fileSize)
        XCTAssertTrue(compressed.keptStandard)
        XCTAssertEqual(PDFDocument(url: fixture.destination)?.pageCount, 1)
    }

    private static func indraResponse(text: String) -> String {
        """
        for file in "$@"; do
            case "$file" in
                *.png) printf '{"file":"%s","page":0,"source":"ocr","lines":[{"text":"\(text)","box":[12,12,215,56]}]}\n' "$file" ;;
            esac
        done
        """
    }

    private struct Fixture {
        let directory: URL
        let pages: [DocumentPage]
        let previousContents = Data("previous destination".utf8)

        var destination: URL { directory.appendingPathComponent("Destination.pdf") }
        var preview: URL { directory.appendingPathComponent("Preview.pdf") }
        var executable: URL { directory.appendingPathComponent("indra-ocr") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let source = directory.appendingPathComponent("Original.pdf")
            var bounds = CGRect(x: 0, y: 0, width: 430, height: 610)
            let context = try XCTUnwrap(CGContext(source as CFURL, mediaBox: &bounds, nil))
            for offset in [20, 50] {
                context.beginPDFPage(nil)
                context.setFillColor(gray: 0.2, alpha: 1)
                context.fill(CGRect(x: offset, y: 100, width: 200, height: 8))
                context.endPDFPage()
            }
            context.closePDF()
            pages = try DocumentPage.pages(at: source, name: "Original")
            try previousContents.write(to: destination)
        }

        func installIndraScript(_ body: String) throws {
            try ("#!/bin/sh\n" + body + "\n").write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func makeImage(width: Int, height: Int, textured: Bool, dpi: Int = 300) throws -> DocumentPage {
            var pixels = Data(repeating: 255, count: width * height)
            if textured {
                var seed: UInt32 = 1
                for index in pixels.indices {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    pixels[index] = UInt8(seed >> 24)
                }
            }
            let provider = try XCTUnwrap(CGDataProvider(data: pixels as CFData))
            let image = try XCTUnwrap(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent
            ))
            let url = directory.appendingPathComponent(UUID().uuidString + ".png")
            let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil
            ))
            CGImageDestinationAddImage(writer, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(writer))
            return try XCTUnwrap(DocumentPage.pages(at: url, name: "Scan", scannerDPI: dpi).first)
        }

        func remove() {
            OCRProcessPolicy.instrumentationFiles.withLock { signals in
                signals = signals.filter { $0.deletingLastPathComponent() != directory }
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
