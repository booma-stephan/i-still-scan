import CoreGraphics
import CoreText
import Darwin
import Foundation
import ImageIO
import OSLog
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

        private var imageSettings: (resolution: Int, quality: Double)? {
            switch self {
            case .none: nil
            case .light: (240, 0.85)
            case .balanced: (150, 0.70)
            case .strong: (110, 0.55)
            }
        }

        fileprivate func makeFilter() throws -> QuartzFilter? {
            guard let (resolution, quality) = imageSettings else { return nil }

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

        fileprivate func downsample(_ sheet: DocumentPage.Sheet) -> DocumentPage.Sheet {
            guard let (resolution, _) = imageSettings,
                  case .image(let image) = sheet.visual, image.bitsPerComponent > 1 else { return sheet }

            // Quartz compresses JPEGs but can leave freshly drawn images at their original resolution.
            let pixelsPerPoint = CGFloat(resolution) / 72
            let scale = min(sheet.originalSize.width * pixelsPerPoint / CGFloat(image.width),
                            sheet.originalSize.height * pixelsPerPoint / CGFloat(image.height))
            guard scale.isFinite, scale < 1 else { return sheet }
            let width = max(1, Int((CGFloat(image.width) * scale).rounded(.down)))
            let height = max(1, Int((CGFloat(image.height) * scale).rounded(.down)))
            let grayscale = image.colorSpace?.model == .monochrome
            let space = grayscale ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB()
            let alpha = grayscale ? CGImageAlphaInfo.none : .noneSkipLast
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue) else { return sheet }
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
            guard let reduced = context.makeImage() else { return sheet }
            return .init(size: sheet.originalSize, visual: .image(reduced), geometry: sheet.geometry)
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
        var recognition: Recognition? = nil
        var keptStandard = false
    }

    static func write(
        pages: [DocumentPage], to destination: URL, indra: URL?,
        compression: Compression = .none, flattenMarkup: Bool = true,
        previewAt preview: URL? = nil, overwrite: Bool = true,
        reuseOCR: Recognition? = nil, reusingPages: [DocumentPage.Version: PageRecognition] = [:],
        ocrInactivityTimeout: TimeInterval = 180, progress: (Progress) -> Void = { _ in }
    ) throws -> Result {
        try Task.checkCancellation()
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("scandesk-export-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }

        let sourceBytes = try Set(pages.map(\.file)).reduce(Int64.zero) { total, url in
            total + Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        let estimate = min(sourceBytes, 512 * 1_024 * 1_024) + 32 * 1_024 * 1_024
        if let free = try staging.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
           Int64(free) < estimate { throw CocoaError(.fileWriteOutOfSpace) }
        let start = ContinuousClock.now
        defer { Logger(subsystem: "local.scandesk.app", category: "PDF").info("Export of \(pages.count) pages took \(String(describing: start.duration(to: .now)))") }
        if let preview {
            progress(.preparingPreview)
            try render(pages: pages, recognized: [:], to: preview, flattenMarkup: flattenMarkup)
            progress(.previewReady(preview))
        }

        let recognition = try reuseOCR ?? indra.map {
            try recognizeText(pages: pages, indra: $0, inactivityTimeout: ocrInactivityTimeout,
                              reusingPages: reusingPages, progress: progress)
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
        return Result(recognizedLines: recognizedLines, ocrPages: recognized.count, fileSize: size, textPages: recognition?.textPages,
                      recognition: recognition, keptStandard: compression != .none && output == standard)
    }

    struct Recognition: Sendable {
        let recognized: [UUID: IndraOCR.PageText]
        let textPages: [String]
    }

    struct PageRecognition: Sendable {
        var embeddedText: String? = nil
        var overlay: IndraOCR.PageText? = nil

        var byteCount: Int {
            let embeddedBytes = embeddedText?.utf8.count ?? 0
            return overlay?.lines.reduce(embeddedBytes) { $0 + $1.text.utf8.count + 128 } ?? embeddedBytes
        }
    }

    static let maxOCRTextBytes = 64 * 1024 * 1024
    static let ocrBatchSize = 16

    static func recognizeText(
        pages: [DocumentPage], indra: URL?, inactivityTimeout: TimeInterval = 180,
        reusingPages: [DocumentPage.Version: PageRecognition] = [:],
        pageFinished: (UUID, PageRecognition) -> Void = { _, _ in },
        progress: (Progress) -> Void = { _ in }
    ) throws -> Recognition {
        try Task.checkCancellation()
        let files = FileManager.default
        let staging = files.temporaryDirectory.appendingPathComponent("scandesk-ocr-\(UUID().uuidString)")
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        progress(.preparingOCR)
        let sanitized = pages.contains(where: \.hasRedactions)
        var results: [UUID: PageRecognition] = [:]
        var textBytes = 0
        func record(_ id: UUID, _ result: PageRecognition) throws {
            textBytes += result.byteCount
            guard textBytes <= maxOCRTextBytes else { throw ScanDeskError.invalidOCR("document text exceeds 64 MiB") }
            results[id] = result
            if !sanitized { pageFinished(id, result) }
        }
        for offset in stride(from: 0, to: pages.count, by: ocrBatchSize) {
            let end = min(offset + ocrBatchSize, pages.count)
            var unread: [DocumentPage] = []
            for page in pages[offset..<end] {
                if !sanitized, let reusable = reusingPages[page.version] {
                    try record(page.id, reusable)
                } else {
                    unread.append(page)
                }
            }
            let inputs = try ocrInputs(for: unread, in: staging, sanitized: sanitized) { id, text in
                try record(id, PageRecognition(embeddedText: text))
            }
            guard !inputs.isEmpty else { continue }
            guard let indra else { throw ScanDeskError.indraUnavailable }
            let alreadyRead = end - inputs.count
            progress(.recognizing(completed: alreadyRead, total: pages.count))
            try IndraOCR.recognize(using: indra, in: staging, inputs: inputs, inactivityTimeout: inactivityTimeout) { id, text, count in
                try record(id, PageRecognition(overlay: text))
                progress(.recognizing(completed: alreadyRead + count, total: pages.count))
            }
            for input in inputs { try files.removeItem(at: staging.appendingPathComponent("\(input.page.uuidString).png")) }
        }
        for page in pages where page.hasRedactions {
            let layout = try page.markupLayout()
            let masks = layout.redactionBounds(in: page.markup)
            guard var text = results[page.id]?.overlay else { continue }
            text.lines.removeAll { line in
                let bounds = line.bounds(in: layout.pageSize, imageSize: text.size)
                return bounds.isEmpty || !layout.pageBounds.intersects(bounds) || masks.contains { $0.intersects(bounds) }
            }
            results[page.id]?.overlay = text
        }
        let textPages = try pages.map { page in
            let result = results[page.id]
            let source = result?.embeddedText ?? result?.overlay?.lines.map(\.text).joined(separator: "\n") ?? ""
            let added = sanitized || page.markup.isEmpty ? [] : try page.markupLayout().visibleText(from: page.markup)
            return ([source] + added).filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return Recognition(recognized: results.compactMapValues(\.overlay), textPages: textPages)
    }

    @discardableResult
    static func publish(from output: URL, to destination: URL, overwrite: Bool) throws -> Int64 {
        try Task.checkCancellation()
        let files = FileManager.default
        let publish = destination.deletingLastPathComponent().appendingPathComponent(".scandesk-\(UUID().uuidString)")
        try files.createDirectory(at: publish, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: publish) }
        let pending = publish.appendingPathComponent("export.pdf")
        try files.copyItem(at: output, to: pending)
        let size = try pending.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try Task.checkCancellation()
        guard renamex_np(pending.path, destination.path, overwrite ? 0 : UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw CocoaError(.fileWriteFileExists, userInfo: [NSURLErrorKey: destination]) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Int64(size)
    }

    private static func ocrInputs(for pages: [DocumentPage], in directory: URL, sanitized: Bool,
                                  embeddedText: (UUID, String) throws -> Void) throws -> [IndraOCR.Input] {
        var inputs: [IndraOCR.Input] = []
        var pdfs: [URL: PDFDocument] = [:]
        for page in pages {
            try Task.checkCancellation()
            if !sanitized, case .pdf(let pageNumber) = page.content, !page.rasterizesEditedPDF {
                if pdfs[page.file] == nil { pdfs[page.file] = PDFDocument(url: page.file) }
                if let text = pdfs[page.file]?.page(at: pageNumber - 1)?.string,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try embeddedText(page.id, text)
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
                try autoreleasepool {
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
                    compression.downsample(sheet).draw(in: context, bounds: bounds)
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
    static let bundledModelVersion = "1.2.0"

    struct Input {
        let page: UUID
        let pixelSize: CGSize
    }

    struct PageText: Sendable {
        let size: CGSize
        var lines: [Line]
    }

    struct Line: Decodable, Sendable {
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

    private static let bundledContents = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Helpers/IndraOCR.app/Contents", isDirectory: true)

    static var bundledLicense: URL? {
        let url = bundledContents.appendingPathComponent("Resources/Indra-Model-License.txt")
        return FileManager.default.isReadableFile(atPath: url.path) ? url : nil
    }

    static var bundledExecutable: URL? {
        let url = bundledContents.appendingPathComponent("MacOS/python3.13")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    static func executable(configuredPath: String, acceptedBundledLicense: Bool) -> URL? {
        if !configuredPath.isEmpty {
            let configured = URL(fileURLWithPath: configuredPath).resolvingSymlinksInPath()
            if configured == bundledExecutable?.resolvingSymlinksInPath() {
                return acceptedBundledLicense && bundledLicense != nil ? bundledExecutable : nil
            }
            return FileManager.default.isExecutableFile(atPath: configured.path) ? configured : nil
        }
        if let bundledExecutable {
            return acceptedBundledLicense && bundledLicense != nil ? bundledExecutable : nil
        }
        let local = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("indra/bin/indra-ocr")
        return FileManager.default.isExecutableFile(atPath: local.path) ? local : nil
    }

    static func recognize(
        using executable: URL, in staging: URL, inputs: [Input],
        inactivityTimeout: TimeInterval = 180, pageFinished: (UUID, PageText, Int) throws -> Void
    ) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw ScanDeskError.indraUnavailable
        }
        let diagnostics = Pipe()
        let output = Pipe()
        let reader = output.fileHandleForReading
        defer { try? reader.close(); try? diagnostics.fileHandleForReading.close() }

        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = staging
        let arguments = ["--format", "json", "--mode", "ocr", "--no-math", "--keep-furniture", "--cores", "1"]
            + inputs.map { "\($0.page.uuidString).png" }
        let usesBundledEngine = executable.standardizedFileURL == bundledExecutable?.standardizedFileURL
        let bundledModels = bundledContents.appendingPathComponent("Resources/Models", isDirectory: true)
        process.arguments = usesBundledEngine
            ? ["-IBu", "-c", "from indra_ocr.cli import main; raise SystemExit(main())", "--model-dir", bundledModels.path] + arguments
            : arguments
        var environment = ProcessInfo.processInfo.environment.filter { ["HOME", "LANG", "LC_ALL", "HF_HOME"].contains($0.key) }
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["TMPDIR"] = staging.path
        environment["HF_HUB_OFFLINE"] = "1"
        environment["TRANSFORMERS_OFFLINE"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        environment["PYTHONUNBUFFERED"] = "1"
        let runtime = executable.deletingLastPathComponent().deletingLastPathComponent()
        let localCache = runtime.deletingLastPathComponent().appendingPathComponent("indra-models", isDirectory: true)
        if runtime.lastPathComponent == "indra", environment["HF_HOME"] == nil {
            environment["HF_HOME"] = localCache.path
            let snapshot = localCache.appendingPathComponent("hub/models--datalab-to--indra-ocr/snapshots/a04fa100e778192aa54d040a983983c6d3ee4ce5")
            if FileManager.default.fileExists(atPath: snapshot.path) { environment["INDRA_OCR_MODEL_DIR"] = snapshot.path }
        }
        let modelCache = usesBundledEngine ? bundledModels : environment["HF_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface")
        OCRProcessPolicy.configure(process, executable: executable, staging: staging, modelCache: modelCache, bundledRuntime: usesBundledEngine ? bundledContents : nil)
        process.environment = environment
        process.standardOutput = output
        process.standardInput = FileHandle.nullDevice
        process.standardError = diagnostics
        try Task.checkCancellation()
        try process.run()
        // A cancelled or timed-out export must not leave the OCR process running.
        defer {
            if process.isRunning {
                let pid = process.processIdentifier
                let ownsGroup = getpgid(pid) == pid
                if ownsGroup { kill(-pid, SIGTERM) } else { process.terminate() }
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                while process.isRunning, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.02) }
                if ownsGroup { kill(-pid, SIGKILL) } else if process.isRunning { kill(pid, SIGKILL) }
            }
            process.waitUntilExit()
        }
        try? output.fileHandleForWriting.close()
        try? diagnostics.fileHandleForWriting.close()
        let stderrFD = diagnostics.fileHandleForReading.fileDescriptor
        guard fcntl(stderrFD, F_SETFL, O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }
        var errorTail = Data()
        var stderrEOF = false
        let descriptor = reader.fileDescriptor
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else { throw POSIXError(.EIO) }
        let sizes = Dictionary(uniqueKeysWithValues: inputs.map { ($0.page, $0.pixelSize) })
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
                      let id = UUID(uuidString: name), let size = sizes[id], seen.insert(id).inserted,
                      response.lines.allSatisfy(\.hasValidBox) else {
                    throw ScanDeskError.invalidOCR(response.file)
                }
                lastProgress = .now
                try pageFinished(id, PageText(size: size, lines: response.lines), seen.count)
            } catch {
                parsingError = error
            }
        }

        var buffer = Data()
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var reachedEOF = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(1800))
        var totalOutput = 0
        while !reachedEOF || !stderrEOF || process.isRunning {
            guard ContinuousClock.now < deadline else { throw ScanDeskError.indraFailed("OCR exceeded the batch time limit.") }
            try Task.checkCancellation()
            if lastProgress.duration(to: .now) >= .seconds(inactivityTimeout) {
                throw ScanDeskError.indraFailed("No page finished within \(Int(inactivityTimeout)) seconds. Try exporting again.")
            }
            var events = [pollfd(fd: reachedEOF ? -1 : descriptor, events: Int16(POLLIN), revents: 0),
                          pollfd(fd: stderrEOF ? -1 : stderrFD, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&events, 2, 100)
            if ready == -1 {
                if errno == EINTR { continue }
                throw POSIXError(.EIO)
            }
            if events[1].revents != 0 {
                let n = Darwin.read(stderrFD, &bytes, bytes.count)
                if n > 0 {
                    errorTail.append(contentsOf: bytes.prefix(n))
                    errorTail = errorTail.suffix(4096)
                } else if n == 0 { stderrEOF = true }
            }
            guard events[0].revents != 0 else { continue }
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
                totalOutput += count
                guard totalOutput <= 32 * 1024 * 1024 else { throw ScanDeskError.invalidOCR("oversized batch") }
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
            let message = String(decoding: errorTail, as: UTF8.self)
                .split(whereSeparator: \.isNewline).last.map { String($0.prefix(350)) }
            throw ScanDeskError.indraFailed(message ?? "Exit code \(process.terminationStatus).")
        }
        if let parsingError { throw parsingError }
        guard seen.count == inputs.count else { throw ScanDeskError.invalidOCR("one or more pages") }
    }
}
