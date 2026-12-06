import CoreGraphics
import Foundation
import XCTest
@testable import ScanDesk

final class PDFExportPresetTests: XCTestCase {
    @MainActor
    func testNamedPresetPersistsUpdatesAndRemoval() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let presets = PDFExportPresets(defaults: defaults)
        let archive = PDFExportSettings(
            naming: .init(pattern: .custom, customTemplate: "{date}_{name}_{pages}", dateFormat: .compact),
            compression: .light, searchable: true, flattenMarkup: false
        )
        let id = try XCTUnwrap(presets.add(named: "  Archive  ", settings: archive))
        XCTAssertNil(presets.add(named: "archive", settings: archive))
        let restored = PDFExportPresets(defaults: defaults)
        XCTAssertEqual(restored.items.first?.id, id)
        XCTAssertEqual(restored.items.first?.name, "Archive")
        XCTAssertEqual(restored.items.first?.settings, archive)

        var updated = archive
        updated.compression = .strong
        updated.searchable = false
        restored.update(id, settings: updated)
        XCTAssertEqual(PDFExportPresets(defaults: defaults).items.first?.settings, updated)
        restored.remove(id)
        XCTAssertTrue(PDFExportPresets(defaults: defaults).items.isEmpty)
    }

    @MainActor
    func testExportSetupUsesSelectedPagesAndRejectsChangedContent() async throws {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: input) }
        var bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let writer = try XCTUnwrap(CGContext(input as CFURL, mediaBox: &bounds, nil))
        for _ in 0..<2 {
            writer.beginPDFPage(nil)
            writer.fill(bounds)
            writer.endPDFPage()
        }
        writer.closePDF()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let document = ScanDocument(defaults: defaults)
        await document.importFiles([input])
        XCTAssertTrue(document.renamePDF(.init(title: "Invoice")))
        let page = document.pages[1]
        document.selection = page.id
        let redaction = try XCTUnwrap(PageMarkup.redaction(in: CGRect(x: 0.1, y: 0.1, width: 0.3, height: 0.2),
                                                          basis: page.adjustments))
        XCTAssertTrue(document.editPageMarkup(page.version, markup: [redaction]))
        let draft = try XCTUnwrap(document.beginExportSetup(searchable: false, selectionOnly: true))
        let options = ScanFilename.Options(pattern: .custom, customTemplate: "{name}_{pages}")
        let filename = try XCTUnwrap(draft.filename(for: options, usesCurrentName: false))
        XCTAssertEqual(filename, "Invoice_1 - Selected Pages - Redacted.pdf")
        XCTAssertEqual(draft.title, "Save Redacted Copy")
        XCTAssertEqual(draft.selection, [page.id])
        XCTAssertFalse(draft.hasFlattenableMarkup)

        document.newDocument()
        XCTAssertEqual(document.pages.count, 2)
        document.endExportSetup()
        document.removeSelection()
        XCTAssertEqual(document.pages.count, 1)
        await document.saveExport(draft, settings: draft.settings, filename: filename, indra: nil)
        XCTAssertEqual(document.errorMessage, "The pages changed while you were setting up the export. Open Export again to review the current pages.")
    }
}
