import CoreGraphics
import Foundation
import PDFKit
import XCTest
@testable import ScanDesk

final class ScanFilenameTests: XCTestCase {
    func testSuggestedNameAppearsInTheDraftPattern() {
        for options in [ScanFilename.Options(pattern: .timestamp), .init(pattern: .custom, customTemplate: "{date}")] {
            var naming = ScanFilename(options: options)
            naming.useSuggestedTitle("Nordlicht")
            XCTAssertEqual(naming.filename(date: .now, pageCount: 1), "Nordlicht.pdf")
        }
        var naming = ScanFilename(options: .init(pattern: .custom, customTemplate: "{name}_{pages}"))
        naming.useSuggestedTitle("Nordlicht")
        XCTAssertEqual(naming.filename(date: .now, pageCount: 2), "Nordlicht_2.pdf")
    }

    func testPresetsAndCustomTokensUseTheDocumentDateAndName() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T13:04:09Z"))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 3_600))
        var naming = ScanFilename(title: "Agreement.pdf")
        for (pattern, expected) in [
            (ScanFilename.Pattern.name, "Agreement.pdf"),
            (.dateThenName, "2026-12-05 - Agreement.pdf"),
            (.nameThenDate, "Agreement - 2026-12-05.pdf"),
            (.timestamp, "2026-12-05 14-04-09.pdf")
        ] {
            naming.options.pattern = pattern
            XCTAssertEqual(naming.filename(date: date, pageCount: 2, timeZone: zone), expected)
        }

        naming = ScanFilename(title: "Agreement {date}", options: .init(
            pattern: .custom, customTemplate: "{date}_{time}_{name}_{pages}p.pdf"
        ))
        XCTAssertEqual(naming.filename(date: date, pageCount: 2, timeZone: zone),
                       "2026-12-05_14-04-09_Agreement {date}_2p.pdf")

        XCTAssertEqual(naming.filename(date: date, pageCount: 1, timeZone: zone, forSelection: true),
                       "2026-12-05_14-04-09_Agreement {date}_1p - Selected Pages.pdf")

        naming.options = .init(pattern: .timestamp, dateFormat: .compact, timeFormat: .hoursMinutes, separator: .underscore)
        XCTAssertEqual(naming.filename(date: date, pageCount: 2, timeZone: zone), "20261205_14-04.pdf")
        naming.options = .init(pattern: .nameThenDate, dateFormat: .dayFirst, separator: .space)
        XCTAssertEqual(naming.filename(date: date, pageCount: 2, timeZone: zone), "Agreement {date} 05.12.2026.pdf")
    }

    func testFilenameIsAVisibleSafeComponentAndMalformedPatternsAreRejected() throws {
        let date = Date()
        var naming = ScanFilename(title: "  ../Köln: Angebote\\2026.pdf  ")
        XCTAssertEqual(naming.filename(date: date, pageCount: 1), "-Köln- Angebote-2026.pdf")

        naming.title = String(repeating: "📄", count: 100)
        let limited = try XCTUnwrap(naming.filename(date: date, pageCount: 1))
        XCTAssertLessThanOrEqual(limited.utf8.count, 255)
        XCTAssertEqual(limited, String(repeating: "📄", count: 62) + ".pdf")
        let selection = try XCTUnwrap(naming.filename(date: date, pageCount: 1, forSelection: true))
        XCTAssertLessThanOrEqual(selection.utf8.count, 255)
        XCTAssertTrue(selection.hasSuffix(" - Selected Pages.pdf"))

        naming.options.pattern = .custom
        for invalid in ["", "  ", "{unknown}", "{name", "name}", "{{name}}"] {
            naming.options.customTemplate = invalid
            XCTAssertNil(naming.filename(date: date, pageCount: 1), invalid)
        }
    }

    @MainActor
    func testShareUsesTheRenamedPDFAndNewDocumentKeepsThePattern() async throws {
        let suite = "ScanFilenameTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Original.pdf")
        var bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let writer = try XCTUnwrap(CGContext(source as CFURL, mediaBox: &bounds, nil))
        writer.beginPDFPage(nil)
        writer.fill(bounds)
        writer.endPDFPage()
        writer.closePDF()

        let document = ScanDocument(defaults: defaults)
        await document.importFiles([source])
        document.renamePDF(.init(title: "June receipts", options: .init(
            pattern: .custom, customTemplate: "{name} - {pages}p",
            dateFormat: .dayFirst, timeFormat: .hoursMinutes, separator: .underscore
        )))
        XCTAssertEqual(document.pdfFilename, "June receipts - 1p.pdf")
        let shared = await document.prepareSharedPDF(searchable: false, indra: nil)
        let url = try XCTUnwrap(shared)
        XCTAssertEqual(url.lastPathComponent, document.pdfFilename)
        XCTAssertEqual(PDFDocument(url: url)?.pageCount, 1)

        let cachedPDF = try XCTUnwrap(document.pdfPreviewURL)
        var renamed = document.pdfNaming
        renamed.title = "July receipts"
        document.renamePDF(renamed)
        let renamedShare = await document.prepareSharedPDF(searchable: false, indra: nil)
        XCTAssertEqual(renamedShare?.lastPathComponent, "July receipts - 1p.pdf")
        XCTAssertEqual(document.pdfPreviewURL, cachedPDF)
        XCTAssertEqual(PDFDocument(url: url)?.pageCount, 1)

        document.newDocument()
        XCTAssertEqual(document.pdfFilename, "Scanned document - 0p.pdf")
        await document.importFiles([source])
        XCTAssertEqual(document.pdfFilename, "Scanned document - 1p.pdf")
        let nextSession = ScanDocument(defaults: defaults)
        XCTAssertEqual(nextSession.pdfNaming.options.pattern, .custom)
        XCTAssertEqual(nextSession.pdfNaming.options.customTemplate, "{name} - {pages}p")
        XCTAssertEqual(nextSession.pdfNaming.options.dateFormat, .dayFirst)
        XCTAssertEqual(nextSession.pdfNaming.options.timeFormat, .hoursMinutes)
        XCTAssertEqual(nextSession.pdfNaming.options.separator, .underscore)
        XCTAssertTrue(nextSession.pdfNaming.title.isEmpty)
    }
}
