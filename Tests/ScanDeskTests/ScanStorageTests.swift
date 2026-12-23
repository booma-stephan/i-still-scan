import CoreGraphics
import Foundation
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class ScanStorageTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private var draft: URL { root.appendingPathComponent("Current Draft") }

    private func pdf(pages: Int) throws -> URL {
        let url = root.appendingPathComponent("source.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 20, y: 20, width: 30, height: 60))
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    @MainActor
    private func export(_ numbers: [Int]?, as name: String, from document: ScanDocument) async throws {
        var request = ScanRequest(command: .exportPDF, filename: name, searchable: false)
        request.pages = numbers
        XCTAssertNil(document.handleMCP(request, scanner: ScannerController(), indra: nil, exportFolder: root.path).error)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while document.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(document.busy)
    }

    @MainActor
    func testSplitExportsCountOnlyWhileEveryPDFExists() async throws {
        let input = try pdf(pages: 3)
        var document: ScanDocument? = ScanDocument(recoveryDirectory: draft)
        await document?.importFiles([input])
        XCTAssertFalse(try XCTUnwrap(document).everyPageIsInASavedPDF)
        try await export([1, 2], as: "a.pdf", from: XCTUnwrap(document))
        XCTAssertFalse(try XCTUnwrap(document).everyPageIsInASavedPDF)
        try await export([3], as: "b.pdf", from: XCTUnwrap(document))
        XCTAssertTrue(try XCTUnwrap(document).everyPageIsInASavedPDF)

        document = nil
        let restored = ScanDocument(recoveryDirectory: draft)
        XCTAssertEqual(restored.pages.count, 3)
        XCTAssertTrue(restored.everyPageIsInASavedPDF)
        try FileManager.default.removeItem(at: root.appendingPathComponent("b.pdf"))
        XCTAssertFalse(restored.everyPageIsInASavedPDF)
    }

    @MainActor
    func testEditingAfterExportNeedsANewPDF() async throws {
        let document = ScanDocument(recoveryDirectory: draft)
        await document.importFiles([try pdf(pages: 1)])
        try await export(nil, as: "a.pdf", from: document)
        XCTAssertTrue(document.everyPageIsInASavedPDF)
        let page = try XCTUnwrap(document.pages.first)
        let mark = try XCTUnwrap(PageMarkup.redaction(in: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.2), basis: .init()))
        XCTAssertTrue(document.editPageMarkup(page.version, markup: [mark]))
        XCTAssertFalse(document.everyPageIsInASavedPDF)
    }

    @MainActor
    func testAutomaticRemovalNeverTouchesUnsavedScans() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ExportedScansPolicy.current(defaults), .ask)
        defaults.set(ExportedScansPolicy.remove.rawValue, forKey: ExportedScansPolicy.key)

        let document = ScanDocument(recoveryDirectory: draft)
        await document.importFiles([try pdf(pages: 2)])
        let file = try XCTUnwrap(document.pages.first?.file)
        XCTAssertTrue(ExportedScansPolicy.resolveOnQuit(document, defaults: defaults))
        XCTAssertEqual(document.pages.count, 2)
        XCTAssertTrue(exists(file))

        try await export(nil, as: "a.pdf", from: document)
        defaults.set(ExportedScansPolicy.keep.rawValue, forKey: ExportedScansPolicy.key)
        XCTAssertTrue(ExportedScansPolicy.resolveOnQuit(document, defaults: defaults))
        XCTAssertTrue(exists(file))
        defaults.set(ExportedScansPolicy.remove.rawValue, forKey: ExportedScansPolicy.key)
        XCTAssertTrue(ExportedScansPolicy.resolveOnQuit(document, defaults: defaults))
        XCTAssertTrue(document.pages.isEmpty)
        XCTAssertFalse(exists(file))
        XCTAssertTrue(exists(root.appendingPathComponent("a.pdf")))
    }

    @MainActor
    func testDamagedDraftIsKeptAsideUntilDeleted() async throws {
        var document: ScanDocument? = ScanDocument(recoveryDirectory: draft)
        await document?.importFiles([try pdf(pages: 1)])
        let file = try XCTUnwrap(document?.pages.first?.file)
        document = nil
        try Data("not a plist".utf8).write(to: draft.appendingPathComponent("Document.plist"))

        var reopened: ScanDocument? = ScanDocument(recoveryDirectory: draft)
        let aside = try XCTUnwrap(reopened?.newlyDamagedDraft)
        XCTAssertNotNil(reopened?.workspace)
        XCTAssertNil(reopened?.errorMessage)
        XCTAssertEqual(reopened?.pages.count, 0)
        let relative = file.resolvingSymlinksInPath().path.dropFirst(draft.resolvingSymlinksInPath().path.count + 1)
        XCTAssertTrue(exists(aside.appendingPathComponent(String(relative))))

        reopened = nil
        let next = ScanDocument(recoveryDirectory: draft)
        XCTAssertNil(next.newlyDamagedDraft)
        XCTAssertEqual(next.damagedDrafts.map(\.lastPathComponent), [aside.lastPathComponent])
        next.deleteDamagedDraft(try XCTUnwrap(next.damagedDrafts.first))
        XCTAssertFalse(exists(aside))
        XCTAssertTrue(next.damagedDrafts.isEmpty)
    }

    func testSweepRemovesOnlyFilesOfFinishedProcesses() throws {
        let id = UUID().uuidString
        let names = ["scandesk-ocr-111-\(id)", "scandesk-export-222-\(id)", "scandesk-drag-\(id)", "scandesk-camera-x-\(id)", "scandesk-ocr-111-notes", "other-111-\(id)"]
        for name in names { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false) }
        let old = root.appendingPathComponent("scandesk-ocr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90000)], ofItemAtPath: old.path)

        TemporaryFiles.sweep(in: root) { $0 == 222 }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), names.dropFirst().sorted())
        XCTAssertTrue(TemporaryFiles.url(.ocr).lastPathComponent.hasPrefix("scandesk-ocr-\(getpid())-"))
    }

    func testFailedScanFolderIsKeptWhileItHoldsAnUnreceivedScan() throws {
        let folder = root.appendingPathComponent("scan")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Scan.tiff")
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        let output = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(output, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(output))

        var delivery = ScanDelivery()
        XCTAssertTrue(delivery.hasUnreceivedScans(in: folder))
        XCTAssertNotNil(try delivery.receive(XCTUnwrap(ScanDelivery.entry(file)), into: root, final: true))
        XCTAssertFalse(delivery.hasUnreceivedScans(in: folder))
    }
}
