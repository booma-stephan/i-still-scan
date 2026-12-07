import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct DocumentPage: Identifiable, Codable, Sendable {
    enum Content: Sendable, Codable { case pdf(Int), image(Int) }

    private(set) var id = UUID()
    let file: URL
    let name: String
    let content: Content
    let scannerDPI: Int?
    var adjustments = PageAdjustments()
    var markup: [PageMarkup] = []
    var sourceMarkup: [PageMarkup] = []

    struct Version: Hashable, Sendable {
        let id: UUID
        let adjustments: PageAdjustments
        let markup: [PageMarkup]
    }

    var version: Version { Version(id: id, adjustments: adjustments, markup: markup) }
    var hasRedactions: Bool { markup.contains { $0.content.isRedaction } }

    func adjusted(_ adjustments: PageAdjustments) -> Self {
        var copy = self
        copy.adjustments = adjustments
        return copy
    }

    var rasterizesEditedPDF: Bool {
        if case .pdf = content { return adjustments.isCropped }
        return false
    }

    static func pages(at url: URL, name: String, scannerDPI: Int? = nil, pageLimit: Int = DocumentImport.maxPages) throws -> [Self] {
        let contents: [Content]
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
           CGImageSourceGetType(source) as String? != UTType.pdf.identifier,
           CGImageSourceGetCount(source) > 0 {
            let count = CGImageSourceGetCount(source)
            guard count <= pageLimit else { throw DocumentImport.Limit("A document can contain up to 5,000 pages.") }
            contents = try (0..<count).map { frame in
                try Task.checkCancellation()
                let properties = CGImageSourceCopyPropertiesAtIndex(source, frame, nil) as? [CFString: Any]
                guard let w = properties?[kCGImagePropertyPixelWidth] as? Int, let h = properties?[kCGImagePropertyPixelHeight] as? Int,
                      w > 0, h > 0, w <= 150_000_000 / h else { throw DocumentImport.Limit("An image exceeds the 150 megapixel limit.") }
                return .image(frame)
            }
        } else if let document = CGPDFDocument(url as CFURL) {
            guard document.isUnlocked else { throw ScanDeskError.lockedPDF(name) }
            guard document.numberOfPages <= pageLimit else { throw DocumentImport.Limit("A document can contain up to 5,000 pages.") }
            contents = (0..<document.numberOfPages).map { .pdf($0 + 1) }
        } else {
            throw ScanDeskError.unreadable(name)
        }
        guard !contents.isEmpty else { throw ScanDeskError.unreadable(name) }
        let pdf = contents.first.flatMap { content -> PDFDocument? in
            if case .pdf = content { return PDFDocument(url: url) }
            return nil
        }
        let quartz = pdf == nil ? nil : CGPDFDocument(url as CFURL)
        return try contents.enumerated().map { index, content in
            try Task.checkCancellation()
            let title = contents.count > 1 ? "\(name) · \(index + 1)" : name
            let notes: [PageMarkup]
            if let pdfPage = pdf?.page(at: index), let quartzPage = quartz?.page(at: index + 1) {
                notes = importedMarkup(pdfPage, quartzPage: quartzPage)
            } else {
                notes = []
            }
            return Self(file: url, name: title, content: content, scannerDPI: scannerDPI,
                        markup: notes, sourceMarkup: notes)
        }
    }

    private static func importedMarkup(_ page: PDFPage, quartzPage: CGPDFPage) -> [PageMarkup] {
        let box = quartzPage.getBoxRect(.cropBox)
        let rotated = !quartzPage.rotationAngle.isMultiple(of: 180)
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0 else { return [] }
        let bounds = CGRect(origin: .zero, size: size)
        let transform = quartzPage.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: false)
        return page.annotations.compactMap { annotation in
            let rect = annotation.bounds.applying(transform).intersection(bounds)
            guard !rect.isEmpty else { return nil }
            let position = CGPoint(x: rect.minX / size.width, y: 1 - rect.maxY / size.height)
            let content: PageMarkup.Content
            switch annotation.type {
            case "Text":
                guard let text = annotation.contents, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                content = .note(text)
            case "FreeText":
                guard let text = annotation.contents, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let fontSize = annotation.font.map { Double($0.pointSize) } ?? 14
                let color = annotation.fontColor?.usingColorSpace(.deviceRGB) ?? .black
                let ink = PageMarkup.InkColor.allCases.min { left, right in
                    func difference(_ candidate: PageMarkup.InkColor) -> CGFloat {
                        let reference = NSColor(cgColor: candidate.color)?.usingColorSpace(.deviceRGB) ?? .black
                        return abs(reference.redComponent - color.redComponent)
                            + abs(reference.greenComponent - color.greenComponent)
                            + abs(reference.blueComponent - color.blueComponent)
                    }
                    return difference(left) < difference(right)
                } ?? .black
                content = .text(.init(text: text, size: fontSize, ink: ink))
            case "Stamp" where PageMarkupLayout.isSignatureStamp(annotation):
                guard let signature = importedSignature(annotation, bounds: rect, transform: transform) else { return nil }
                content = .signature(signature)
            default:
                return nil
            }
            return PageMarkup(content: content, at: position, basis: PageAdjustments(), width: rect.width / size.width)
        }
    }

    private static func importedSignature(_ annotation: PDFAnnotation, bounds: CGRect,
                                          transform: CGAffineTransform) -> PageMarkup.Signature? {
        let scale = min(3, 1_200 / max(bounds.width, bounds.height))
        guard scale.isFinite, scale > 0 else { return nil }
        let width = max(Int((bounds.width * scale).rounded()), 1)
        let height = max(Int((bounds.height * scale).rounded()), 1)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        context.concatenate(transform)
        annotation.draw(with: .cropBox, in: context)
        return context.makeImage().flatMap(PageMarkup.Signature.init(bitmap:))
    }

    func render(maxPixels: Int) throws -> CGImage {
        if adjustments.isOriginal, case .image(let index) = content {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = Self.image(source: source, index: index, maxPixels: maxPixels) else {
                throw ScanDeskError.unreadable(name)
            }
            return image
        }
        let cropFraction = min(adjustments.crop.width, adjustments.crop.height)
        let decodingLimit = min(Int((CGFloat(maxPixels) / cropFraction).rounded(.up)), 10_000)
        let sheet = try originalSheet(imageLimit: decodingLimit).adjusted(adjustments)
        return try render(sheet, maxPixels: maxPixels)
    }

    private func render(_ sheet: Sheet, maxPixels: Int, includeMarkup: Bool = false, noteIcons: Bool = true) throws -> CGImage {
        let longestEdge = max(sheet.size.width, sheet.size.height)
        let width = max(Int((sheet.size.width / longestEdge * CGFloat(maxPixels)).rounded()), 1)
        let height = max(Int((sheet.size.height / longestEdge * CGFloat(maxPixels)).rounded()), 1)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { throw ScanDeskError.unreadable(name) }
        context.scaleBy(x: CGFloat(width) / sheet.size.width, y: CGFloat(height) / sheet.size.height)
        sheet.draw(in: context, bounds: CGRect(origin: .zero, size: sheet.size))
        if includeMarkup {
            PageMarkupLayout(originalSize: sheet.originalSize, current: adjustments).draw(markup, in: context, noteIcons: noteIcons)
        }
        guard let image = context.makeImage() else { throw ScanDeskError.unreadable(name) }
        return image
    }

    private actor PreviewRenderer {
        static let thumbnail = PreviewRenderer()
        static let document = PreviewRenderer()

        func image(for page: DocumentPage, maxPixels: Int) -> CGImage? {
            guard !Task.isCancelled else { return nil }
            if page.markup.isEmpty { return try? page.render(maxPixels: maxPixels) }
            return try? page.markupPreview(maxPixels: maxPixels, includeMarkup: true).image
        }
    }

    func renderPreview(maxPixels: Int, priority: TaskPriority) async -> CGImage? {
        let renderer = maxPixels <= 512 ? PreviewRenderer.thumbnail : PreviewRenderer.document
        return await renderer.image(for: self, maxPixels: maxPixels)
    }

    func markupPreview(maxPixels: Int, includeMarkup: Bool = false) throws -> (image: CGImage, layout: PageMarkupLayout) {
        let cropFraction = min(adjustments.crop.width, adjustments.crop.height)
        let decodingLimit = min(Int((CGFloat(maxPixels) / cropFraction).rounded(.up)), 10_000)
        let sheet = try originalSheet(imageLimit: decodingLimit).adjusted(adjustments)
        let image = try render(sheet, maxPixels: maxPixels, includeMarkup: includeMarkup)
        return (image, PageMarkupLayout(originalSize: sheet.originalSize, current: adjustments))
    }

    // Render pixels into a fresh bitmap so no source PDF objects, image data, or annotations are copied.
    func sanitizedBitmap(maxPixels: Int = 6_000) throws -> (size: CGSize, image: CGImage) {
        let sheet = try originalSheet(imageLimit: 10_000).adjusted(adjustments)
        let longestEdge = max(sheet.size.width, sheet.size.height)
        let pixels = max(Int(min((longestEdge * 300 / 72).rounded(.up), CGFloat(maxPixels))), 1)
        let bitmap = try render(sheet, maxPixels: pixels, includeMarkup: true, noteIcons: false)
        return (sheet.size, bitmap)
    }

    func markupLayout() throws -> PageMarkupLayout {
        let original = try originalSheet(imageLimit: 1)
        return PageMarkupLayout(originalSize: original.size, current: adjustments)
    }

    func sheet() throws -> Sheet {
        let sheet = try originalSheet(imageLimit: 10_000).adjusted(adjustments)
        guard rasterizesEditedPDF else { return sheet }
        // The clipped area must be absent from the output, including any digital text.
        let longestEdge = max(sheet.size.width, sheet.size.height)
        let pixels = Int(min((longestEdge * 300 / 72).rounded(.up), 6_000))
        return Sheet(size: sheet.size, visual: .image(try render(sheet, maxPixels: max(pixels, 1))))
    }

    private func originalSheet(imageLimit: Int) throws -> Sheet {
        switch content {
        case .pdf(let pageNumber):
            guard let document = CGPDFDocument(file as CFURL), let page = document.page(at: pageNumber) else {
                throw ScanDeskError.unreadable(name)
            }
            let box = page.getBoxRect(.cropBox)
            let rotated = !page.rotationAngle.isMultiple(of: 180)
            let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
            guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
                throw ScanDeskError.unreadable(name)
            }
            return Sheet(size: size, visual: .pdf(page))
        case .image(let index):
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = Self.image(source: source, index: index, maxPixels: imageLimit) else {
                throw ScanDeskError.unreadable(name)
            }
            let metadata = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
            let rawWidth = (metadata?[kCGImagePropertyPixelWidth as String] as? NSNumber)?.doubleValue
            let rawHeight = (metadata?[kCGImagePropertyPixelHeight as String] as? NSNumber)?.doubleValue
            let orientation = (metadata?[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
            let flipped = (5...8).contains(orientation)
            let width = (flipped ? rawHeight : rawWidth) ?? Double(image.width)
            let height = (flipped ? rawWidth : rawHeight) ?? Double(image.height)
            let rawDPIX = (metadata?[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue
            let rawDPIY = (metadata?[kCGImagePropertyDPIHeight as String] as? NSNumber)?.doubleValue
            let dpiX = Self.dpi(flipped ? rawDPIY : rawDPIX, fallback: scannerDPI)
            let dpiY = Self.dpi(flipped ? rawDPIX : rawDPIY, fallback: scannerDPI)
            return Sheet(size: CGSize(width: width * 72 / dpiX, height: height * 72 / dpiY), visual: .image(image))
        }
    }

    private static func dpi(_ metadata: Double?, fallback: Int?) -> Double {
        if let metadata, (30...4_800).contains(metadata) { return metadata }
        if let fallback, fallback > 0 { return Double(fallback) }
        return 150
    }

    private static func image(source: CGImageSource, index: Int, maxPixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }

    struct Sheet {
        enum Visual {
            case pdf(CGPDFPage)
            case image(CGImage)
        }

        let originalSize: CGSize
        let visual: Visual
        let geometry: PageAdjustments.Geometry?

        init(size: CGSize, visual: Visual, geometry: PageAdjustments.Geometry? = nil) {
            originalSize = size
            self.visual = visual
            self.geometry = geometry
        }

        var size: CGSize { geometry?.bounds.size ?? originalSize }

        func adjusted(_ adjustments: PageAdjustments) -> Self {
            guard !adjustments.isOriginal else { return self }
            return Sheet(size: originalSize, visual: visual, geometry: adjustments.geometry(for: originalSize))
        }

        func draw(in context: CGContext, bounds: CGRect) {
            context.saveGState()
            defer { context.restoreGState() }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.clip(to: bounds)
            if let geometry {
                context.translateBy(x: bounds.minX, y: bounds.minY)
                context.scaleBy(x: bounds.width / size.width, y: bounds.height / size.height)
                context.concatenate(geometry.contentTransform(originalSize: originalSize))
                drawOriginal(in: context, bounds: CGRect(origin: .zero, size: originalSize))
            } else {
                drawOriginal(in: context, bounds: bounds)
            }
        }

        private func drawOriginal(in context: CGContext, bounds: CGRect) {
            switch visual {
            case .pdf(let page):
                context.concatenate(page.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: false))
                context.drawPDFPage(page)
            case .image(let image):
                context.interpolationQuality = .high
                context.draw(image, in: bounds)
            }
        }
    }
}

enum ScanDeskError: LocalizedError {
    case unreadable(String)
    case lockedPDF(String)
    case indraUnavailable
    case indraFailed(String)
    case invalidOCR(String)
    case pdfWriter

    var errorDescription: String? {
        switch self {
        case .unreadable(let name): "Could not read \(name)."
        case .lockedPDF(let name): "\(name) is password-protected. Import an unlocked copy."
        case .indraUnavailable: "Choose an Indra OCR executable in Settings before exporting a searchable PDF."
        case .indraFailed(let message): "Indra could not recognize the pages. \(message)"
        case .invalidOCR(let name): "Indra did not return valid results for \(name)."
        case .pdfWriter: "Could not create the PDF."
        }
    }
}
