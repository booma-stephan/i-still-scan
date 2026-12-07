import AppKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

final class PageFilePromise: NSObject, NSFilePromiseProviderDelegate {
    private enum FileContent {
        case pdfPage(Int)
        case originalImage
        case imageFrame(Int)
        case cleanPage(DocumentPage)
        case editedPage(DocumentPage)
    }

    private static let writes: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "I Still Scan page copies"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    let filename: String
    private let type: UTType
    private let content: FileContent
    private let directory: URL
    private let source: URL

    init(page: DocumentPage, number: Int, pageCount: Int, cleanCopy: Bool = false) throws {
        if cleanCopy {
            type = .pdf
            content = .cleanPage(page)
        } else if page.hasRedactions || !page.adjustments.isOriginal || page.markup != page.sourceMarkup {
            type = .pdf
            content = .editedPage(page)
        } else {
            switch page.content {
            case .pdf(let number):
                type = .pdf
                content = .pdfPage(number)
            case .image(let index):
                guard let image = CGImageSourceCreateWithURL(page.file as CFURL, nil),
                      let identifier = CGImageSourceGetType(image),
                      let imageType = UTType(identifier as String),
                      index < CGImageSourceGetCount(image) else { throw ScanDeskError.unreadable(page.name) }
                if CGImageSourceGetCount(image) == 1, imageType.preferredFilenameExtension != nil {
                    type = imageType
                    content = .originalImage
                } else {
                    type = .tiff
                    content = .imageFrame(index)
                }
            }
        }

        let digits = max(2, String(pageCount).count)
        let pageNumber = String(format: "%0*ld", Int32(digits), number)
        let suffix = page.hasRedactions ? " - Redacted" : ""
        filename = "Page \(pageNumber)\(suffix).\(type.preferredFilenameExtension ?? "tiff")"

        // The destination may request the copy even after the source page leaves the queue.
        let files = FileManager.default
        let snapshot = files.temporaryDirectory.appendingPathComponent("scandesk-drag-\(UUID().uuidString)")
        let source = snapshot.appendingPathComponent(page.file.lastPathComponent)
        try files.createDirectory(at: snapshot, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        do {
            do { try files.linkItem(at: page.file, to: source) }
            catch { try files.copyItem(at: page.file, to: source) }
        } catch {
            try? files.removeItem(at: snapshot)
            throw error
        }
        self.directory = snapshot
        self.source = source
        super.init()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    @MainActor
    func provider() -> NSFilePromiseProvider {
        let declaredType = type.conforms(to: .data) ? type : .data
        let provider = NSFilePromiseProvider(fileType: declaredType.identifier, delegate: self)
        provider.userInfo = self // Keep the weak delegate and its source snapshot alive with the promise.
        return provider
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType type: String) -> String {
        filename
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
        Self.writes
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                        completionHandler: @escaping (Error?) -> Void) {
        do {
            try write(to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    func write(to url: URL) throws {
        let files = FileManager.default
        let staging = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(url.pathExtension)
        defer { try? files.removeItem(at: staging) }
        switch content {
        case .cleanPage(let original):
            let snapshot = DocumentPage(file: source, name: original.name, content: original.content,
                                        scannerDPI: original.scannerDPI, adjustments: original.adjustments, markup: original.markup)
            let bitmap = try snapshot.sanitizedBitmap()
            var box = CGRect(origin: .zero, size: bitmap.size)
            guard let context = CGContext(staging as CFURL, mediaBox: &box, nil) else { throw ScanDeskError.pdfWriter }
            context.beginPDFPage(nil)
            context.draw(bitmap.image, in: box)
            context.endPDFPage()
            context.closePDF()
        case .editedPage(let original):
            let snapshot = DocumentPage(file: source, name: original.name, content: original.content,
                                        scannerDPI: original.scannerDPI, adjustments: original.adjustments, markup: original.markup)
            _ = try PDFExport.write(pages: [snapshot], to: staging, indra: nil)
        case .pdfPage(let number):
            guard let document = PDFDocument(url: source), let page = document.page(at: number - 1) else {
                throw ScanDeskError.unreadable(filename)
            }
            let singlePage = PDFDocument()
            singlePage.insert(page, at: 0)
            guard singlePage.write(to: staging) else { throw CocoaError(.fileWriteUnknown) }
        case .imageFrame(let index):
            guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let writer = CGImageDestinationCreateWithURL(staging as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
                throw ScanDeskError.unreadable(filename)
            }
            CGImageDestinationAddImageFromSource(writer, image, index, nil)
            guard CGImageDestinationFinalize(writer) else { throw CocoaError(.fileWriteUnknown) }
        case .originalImage:
            try files.copyItem(at: source, to: url)
            return
        }
        try files.moveItem(at: staging, to: url)
    }
}
