import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import PDFKit
import Quartz
import UniformTypeIdentifiers

enum PDFExport {
    enum Compression: String, CaseIterable, Codable, Sendable {
        case none, light, balanced, strong

        var title: String {
            switch self {
            case .none: "None"
            case .light: "Light (240 dpi)"
            case .balanced: "Balanced (150 dpi)"
            case .strong: "Strong (110 dpi)"
            }
        }

        fileprivate func makeFilter() throws -> QuartzFilter? {
            let resolution: Int
            let quality: Double
            switch self {
            case .none: return nil
            case .light: (resolution, quality) = (240, 0.85)
            case .balanced: (resolution, quality) = (150, 0.70)
            case .strong: (resolution, quality) = (110, 0.55)
            }

            // Use the image settings from the system's Reduce File Size filter.
            guard let filter = QuartzFilter(properties: [
                "Name": title,
                "FilterType": 1,
                "Domains": ["Applications": true],
                "FilterData": ["ColorSettings": ["ImageSettings": [
                    "ImageCompression": "ImageJPEGCompress",
                    "Compression Quality": quality,
                    "ImageScaleSettings": [
                        "ImageResolution": resolution,
                        "ImageScaleInterpolate": true,
                        "ImageSizeMax": 0,
                        "ImageSizeMin": 0
                    ]
                ]]]
            ]) else { throw ScanDeskError.pdfWriter }
            return filter
        }
    }

    enum Progress: Sendable {
        case preparingPreview
        case previewReady(URL)
        case preparingOCR
        case recognizing(completed: Int, total: Int)
        case compressingPDF
        case savingPDF
    }

    struct Result: Sendable {
        let recognizedLines: Int
        let ocrPages: Int
        let fileSize: Int64
        var textPages: [String]? = nil
    }

    static func write(
        pages: [DocumentPage], to destination: URL, indra: URL?,
        compression: Compression = .none, flattenMarkup: Bool = true,
        previewAt preview: URL? = nil, overwrite: Bool = true,
        ocrInactivityTimeout: TimeInterval = 180, progress: (Progress) -> Void = { _ in }
    ) throws -> Result {
        try Task.checkCancellation()
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("scandesk-export-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }

        if let preview {
            progress(.preparingPreview)
            try render(pages: pages, recognized: [:], to: preview, flattenMarkup: flattenMarkup)
            progress(.previewReady(preview))
        }

        let recognition = try indra.map {
            try recognizeText(pages: pages, indra: $0, inactivityTimeout: ocrInactivityTimeout, progress: progress)
        }
        let recognized = recognition?.recognized ?? [:]

        progress(compression == .none ? .savingPDF : .compressingPDF)
        let recognizedLines = recognized.values.reduce(0) { $0 + $1.lines.count }
        let standard: URL
        if let preview, recognizedLines == 0 {
            standard = preview
        } else {
            standard = staging.appendingPathComponent("export.pdf")
            try render(pages: pages, recognized: recognized, to: standard, flattenMarkup: flattenMarkup)
        }
        var output = standard
        if compression != .none {
            let candidate = staging.appendingPathComponent("compressed.pdf")
            try render(pages: pages, recognized: recognized, to: candidate, compression: compression, flattenMarkup: flattenMarkup)
            let standardSize = try standard.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let candidateSize = try candidate.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if let standardSize, let candidateSize, candidateSize < standardSize {
                output = candidate
            }
            progress(.savingPDF)
        }
        let size = try publish(from: output, to: destination, overwrite: overwrite)
        return Result(recognizedLines: recognizedLines, ocrPages: recognized.count, fileSize: size, textPages: recognition?.textPages)
    }

    struct Recognition {
        let recognized: [UUID: IndraOCR.PageText]
        let textPages: [String]
    }

    static func recognizeText(
        pages: [DocumentPage], indra: URL?, inactivityTimeout: TimeInterval = 180,
        progress: (Progress) -> Void = { _ in }
    ) throws -> Recognition {
        try Task.checkCancellation()
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("scandesk-ocr-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        progress(.preparingOCR)
        var existing: [UUID: String] = [:]
        let sanitized = pages.contains(where: \.hasRedactions)
        let inputs = try ocrInputs(for: pages, in: staging, sanitized: sanitized, existingText: &existing)
        var recognized: [UUID: IndraOCR.PageText] = [:]
        for input in inputs { recognized[input.page] = .init(size: input.pixelSize, lines: []) }
        if !inputs.isEmpty {
            guard let indra else { throw ScanDeskError.indraUnavailable }
            progress(.recognizing(completed: 0, total: inputs.count))
            try IndraOCR.recognize(using: indra, in: staging, pageIDs: inputs.map(\.page), results: &recognized,
                                   inactivityTimeout: inactivityTimeout) {
                progress(.recognizing(completed: $0, total: inputs.count))
            }
        }
        for page in pages where page.hasRedactions {
            let layout = try page.markupLayout()
            let masks = layout.redactionBounds(in: page.markup)
            guard var text = recognized[page.id] else { continue }
            text.lines.removeAll { line in
                let bounds = line.bounds(in: layout.pageSize, imageSize: text.size)
                return bounds.isEmpty || !layout.pageBounds.intersects(bounds) || masks.contains { $0.intersects(bounds) }
            }
            recognized[page.id] = text
        }
        let textPages = try pages.map { page in
            let source = existing[page.id] ?? recognized[page.id]?.lines.map(\.text).joined(separator: "\n") ?? ""
            let added = sanitized || page.markup.isEmpty ? [] : try page.markupLayout().visibleText(from: page.markup)
            return ([source] + added).filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return Recognition(recognized: recognized, textPages: textPages)
    }

    @discardableResult
    static func publish(from output: URL, to destination: URL, overwrite: Bool) throws -> Int64 {
        try Task.checkCancellation()
        let files = FileManager.default
        let data = try Data(contentsOf: output, options: .mappedIfSafe)
        try Task.checkCancellation()
        if overwrite {
            try data.write(to: destination, options: .atomic)
        } else {
            let publish = destination.deletingLastPathComponent().appendingPathComponent(".scandesk-\(UUID().uuidString)")
            try files.createDirectory(at: publish, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: publish) }
            let pending = publish.appendingPathComponent("export.pdf")
            try data.write(to: pending)
            try Task.checkCancellation()
            guard renamex_np(pending.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination]) }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        return Int64(data.count)
    }

    private static func ocrInputs(for pages: [DocumentPage], in directory: URL, sanitized: Bool,
                                  existingText: inout [UUID: String]) throws -> [IndraOCR.Input] {
        var inputs: [IndraOCR.Input] = []
        var pdfs: [URL: PDFDocument] = [:]
        for page in pages {
            try Task.checkCancellation()
            if !sanitized, case .pdf(let pageNumber) = page.content, !page.rasterizesEditedPDF {
                if pdfs[page.file] == nil { pdfs[page.file] = PDFDocument(url: page.file) }
                if let text = pdfs[page.file]?.page(at: pageNumber - 1)?.string,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    existingText[page.id] = text
                    continue
                }
            }
            let image = try sanitized ? page.sanitizedBitmap(maxPixels: 2_500).image : page.render(maxPixels: 2_500)
            let url = directory.appendingPathComponent("\(page.id.uuidString).png")
            guard let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw ScanDeskError.unreadable(page.name)
            }
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { throw ScanDeskError.unreadable(page.name) }
            inputs.append(.init(page: page.id, pixelSize: CGSize(width: image.width, height: image.height)))
        }
        return inputs
    }

    private static func render(
        pages: [DocumentPage], recognized: [UUID: IndraOCR.PageText], to output: URL,
        compression: Compression = .none, flattenMarkup: Bool
    ) throws {
        var annotationsByPage: [(index: Int, annotations: [PDFAnnotation])] = []
        let sanitized = pages.contains(where: \.hasRedactions)
        do {
            let filter = try compression.makeFilter()
            guard !pages.isEmpty, let context = CGContext(output as CFURL, mediaBox: nil, nil) else {
                throw ScanDeskError.pdfWriter
            }
            defer { withExtendedLifetime(filter) { context.closePDF() } }
            if let filter, !filter.apply(to: context) { throw ScanDeskError.pdfWriter }
            for (index, page) in pages.enumerated() {
                try Task.checkCancellation()
                let sheet: DocumentPage.Sheet
                if sanitized {
                    let bitmap = try page.sanitizedBitmap()
                    sheet = .init(size: bitmap.size, visual: .image(bitmap.image))
                } else {
                    sheet = try page.sheet()
                }
                var bounds = CGRect(origin: .zero, size: sheet.size)
                let box = Data(bytes: &bounds, count: MemoryLayout<CGRect>.size)
                context.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                sheet.draw(in: context, bounds: bounds)
                if let text = recognized[page.id] { draw(text: text, in: bounds, context: context) }
                if !sanitized, !page.markup.isEmpty {
                    let layout = try page.markupLayout()
                    if flattenMarkup { layout.draw(page.markup, in: context) }
                    let annotations = layout.annotations(from: page.markup, flatten: flattenMarkup)
                    if !annotations.isEmpty { annotationsByPage.append((index, annotations)) }
                }
                context.endPDFPage()
            }
        }
        guard !annotationsByPage.isEmpty else { return }
        try Task.checkCancellation()
        guard let pdf = PDFDocument(url: output), pdf.pageCount == pages.count else { throw ScanDeskError.pdfWriter }
        for (index, annotations) in annotationsByPage {
            try Task.checkCancellation()
            guard let page = pdf.page(at: index) else { throw ScanDeskError.pdfWriter }
            annotations.forEach(page.addAnnotation)
        }
        let annotated = output.deletingLastPathComponent().appendingPathComponent("Markup-\(UUID().uuidString).pdf")
        defer { try? FileManager.default.removeItem(at: annotated) }
        guard pdf.write(to: annotated) else { throw ScanDeskError.pdfWriter }
        try Task.checkCancellation()
        guard rename(annotated.path, output.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func draw(text: IndraOCR.PageText, in bounds: CGRect, context: CGContext) {
        for line in text.lines {
            let lineBounds = line.bounds(in: bounds.size, imageSize: text.size)
            let width = lineBounds.width
            let height = lineBounds.height
            guard width > 0, height > 0, !line.text.isEmpty else { continue }

            let font = CTFontCreateWithName("Helvetica" as CFString, max(height * 0.9, 1), nil)
            let value = NSAttributedString(string: line.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            let textLine = CTLineCreateWithAttributedString(value)
            let advance = CTLineGetTypographicBounds(textLine, nil, nil, nil)
            guard advance > 0 else { continue }
            context.saveGState()
            context.translateBy(x: lineBounds.minX, y: lineBounds.minY + height * 0.12)
            context.scaleBy(x: width / advance, y: 1)
            context.setTextDrawingMode(.invisible)
            context.textMatrix = .identity
            context.textPosition = .zero
            CTLineDraw(textLine, context)
            context.restoreGState()
        }
    }
}

enum IndraOCR {
    struct Input {
        let page: UUID
        let pixelSize: CGSize
    }

    struct PageText {
        let size: CGSize
        var lines: [Line]
    }

    struct Line: Decodable {
        let text: String
        let box: [Double]

        var hasValidBox: Bool { box.count == 4 && box.allSatisfy(\.isFinite) }

        func bounds(in pageSize: CGSize, imageSize: CGSize) -> CGRect {
            guard box[2] > box[0], box[3] > box[1] else { return .zero }
            let scaleX = pageSize.width / imageSize.width
            let scaleY = pageSize.height / imageSize.height
            return CGRect(x: box[0] * scaleX, y: pageSize.height - box[3] * scaleY,
                          width: (box[2] - box[0]) * scaleX, height: (box[3] - box[1]) * scaleY)
        }
    }

    private struct Response: Decodable {
        let file: String
        let page: Int
        let source: String
        let lines: [Line]
    }

    static func executable(configuredPath: String) -> URL? {
        if configuredPath.isEmpty { return defaultExecutable }
        return FileManager.default.isExecutableFile(atPath: configuredPath) ? URL(fileURLWithPath: configuredPath) : nil
    }

    private static var defaultExecutable: URL? {
        if let path = ProcessInfo.processInfo.environment["SCAN_DESK_INDRA"],
           FileManager.default.isExecutableFile(atPath: path) { return URL(fileURLWithPath: path) }
        let local = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("indra/bin/indra-ocr")
        return FileManager.default.isExecutableFile(atPath: local.path) ? local : nil
    }

    static func recognize(
        using executable: URL, in staging: URL, pageIDs: [UUID], results: inout [UUID: PageText],
        inactivityTimeout: TimeInterval = 180, pageFinished: (Int) -> Void
    ) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ScanDeskError.indraUnavailable
        }
        let stderr = staging.appendingPathComponent("indra.log")
        try Data().write(to: stderr)
        let output = Pipe()
        let log = try FileHandle(forWritingTo: stderr)
        let reader = output.fileHandleForReading
        defer { try? reader.close(); try? log.close() }

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = staging
        process.arguments = ["--format", "json", "--mode", "ocr", "--no-math", "--keep-furniture", "--cores", "1"]
        process.arguments?.append(contentsOf: pageIDs.map { "\($0.uuidString).png" })
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["PYTHONUNBUFFERED"] = "1"
        let runtime = executable.deletingLastPathComponent().deletingLastPathComponent()
        let localCache = runtime.deletingLastPathComponent().appendingPathComponent("indra-models", isDirectory: true)
        if runtime.lastPathComponent == "indra", environment["HF_HOME"] == nil {
            environment["HF_HOME"] = localCache.path
        }
        process.environment = environment
        process.standardOutput = output
        process.standardError = log
        try Task.checkCancellation()
        try process.run()
        // A cancelled or timed-out export must not leave the OCR process running.
        defer {
            if process.isRunning {
                process.terminate()
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                while process.isRunning, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.02) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
        }
        try? output.fileHandleForWriting.close()
        let descriptor = reader.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }
        var seen = Set<UUID>()
        let decoder = JSONDecoder()
        var parsingError: Error?
        var lastProgress = ContinuousClock.now
        func consume(_ row: Data) {
            guard !row.isEmpty, parsingError == nil else { return }
            do {
                let response = try decoder.decode(Response.self, from: row)
                let name = URL(fileURLWithPath: response.file).deletingPathExtension().lastPathComponent
                guard response.page == 0, response.source == "ocr",
                      let id = UUID(uuidString: name), results[id] != nil, seen.insert(id).inserted,
                      response.lines.allSatisfy(\.hasValidBox) else {
                    throw ScanDeskError.invalidOCR(response.file)
                }
                results[id]?.lines = response.lines
                lastProgress = .now
                pageFinished(seen.count)
            } catch {
                parsingError = error
            }
        }

        var buffer = Data()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false
        while !reachedEOF || process.isRunning {
            try Task.checkCancellation()
            if lastProgress.duration(to: .now) >= .seconds(inactivityTimeout) {
                throw ScanDeskError.indraFailed("No page finished within \(Int(inactivityTimeout)) seconds. Try exporting again.")
            }
            var descriptorEvent = pollfd(fd: reachedEOF ? -1 : descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptorEvent, 1, 100)
            if ready == -1 {
                if errno == EINTR { continue }
                throw POSIXError(.EIO)
            }
            guard ready > 0 else { continue }
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count == -1 {
                if errno == EAGAIN || errno == EINTR { continue }
                throw POSIXError(.EIO)
            }
            if count == 0 {
                reachedEOF = true
                consume(buffer)
                buffer.removeAll()
            } else {
                buffer.append(contentsOf: bytes.prefix(count))
            }
            while let newline = buffer.firstIndex(of: 0x0A) {
                consume(buffer[..<newline])
                buffer.removeSubrange(...newline)
            }
            // Bound malformed output as well as a completely silent subprocess.
            if buffer.count > 16 * 1024 * 1024 { throw ScanDeskError.invalidOCR("oversized response") }
            if let parsingError { throw parsingError }
        }
        consume(buffer)
        try Task.checkCancellation()

        guard process.terminationStatus == 0 else {
            let message = (try? String(contentsOf: stderr, encoding: .utf8))?
                .split(whereSeparator: \.isNewline).last.map { String($0.prefix(350)) }
            throw ScanDeskError.indraFailed(message ?? "Exit code \(process.terminationStatus).")
        }
        if let parsingError { throw parsingError }
        guard seen.count == results.count else { throw ScanDeskError.invalidOCR("one or more pages") }
    }
}
