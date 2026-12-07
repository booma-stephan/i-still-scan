import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct PageMarkup: Identifiable, Codable, Hashable, Sendable {
    enum InkColor: String, Codable, CaseIterable, Sendable {
        case black = "Black", blue = "Blue", red = "Red"

        var color: CGColor {
            switch self {
            case .black: CGColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1)
            case .blue: CGColor(red: 0.05, green: 0.24, blue: 0.65, alpha: 1)
            case .red: CGColor(red: 0.69, green: 0.13, blue: 0.14, alpha: 1)
            }
        }
    }

    struct TextBox: Hashable, Codable, Sendable {
        var text = ""
        var size = 14.0
        var ink = InkColor.black

        func framesetter() -> CTFramesetter {
            CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink.color
            ]))
        }
    }

    struct Point: Codable, Hashable, Sendable {
        let x: Double
        let y: Double
        var cgPoint: CGPoint { CGPoint(x: x, y: y) }
    }

    struct Signature: Codable, Hashable, Sendable {
        enum Artwork: Codable, Hashable, Sendable {
            case drawing([[Point]])
            case bitmap(Data)
        }

        let artwork: Artwork
        let aspectRatio: Double

        init?(drawing: [[Point]]) {
            let strokes = drawing.filter { $0.count > 1 }
            let points = strokes.flatMap { $0 }
            guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
                  let minY = points.map(\.y).min(), let maxY = points.map(\.y).max(),
                  maxX - minX > 2 || maxY - minY > 2 else { return nil }
            let width = max(maxX - minX + 8, 8)
            let height = max(maxY - minY + 8, 8)
            artwork = .drawing(strokes.map { stroke in
                stroke.map { Point(x: ($0.x - minX + 4) / width, y: ($0.y - minY + 4) / height) }
            })
            aspectRatio = width / height
        }

        init(contentsOf url: URL) throws {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1_200
                  ] as CFDictionary) else { throw ScanDeskError.unreadable(url.lastPathComponent) }
            guard let signature = Self(bitmap: image) else { throw ScanDeskError.unreadable(url.lastPathComponent) }
            self = signature
        }

        init?(bitmap image: CGImage) {
            let png = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(writer, image, nil)
            guard CGImageDestinationFinalize(writer) else { return nil }
            artwork = .bitmap(png as Data)
            aspectRatio = Double(image.width) / Double(image.height)
        }

        func drawing(in size: CGSize, padding: CGFloat) -> [[Point]] {
            guard case .drawing(let strokes) = artwork else { return [] }
            let width = min(size.width - 2 * padding, (size.height - 2 * padding) * aspectRatio)
            let height = width / aspectRatio
            return strokes.map { stroke in
                stroke.map { point in
                    Point(x: (size.width - width) / 2 + point.x * width,
                          y: (size.height - height) / 2 + point.y * height)
                }
            }
        }

        func draw(in context: CGContext, rect: CGRect) {
            switch artwork {
            case .bitmap(let png):
                if let source = CGImageSourceCreateWithData(png as CFData, nil),
                   let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                    context.draw(image, in: rect)
                }
            case .drawing(let strokes):
                context.setStrokeColor(InkColor.black.color)
                context.setLineCap(.round)
                context.setLineJoin(.round)
                context.setLineWidth(max(1, min(rect.width, rect.height) * 0.028))
                for stroke in strokes {
                    let points = stroke.map { CGPoint(x: rect.minX + $0.x * rect.width, y: rect.maxY - $0.y * rect.height) }
                    context.addLines(between: points)
                }
                context.strokePath()
            }
        }
    }

    enum Content: Hashable, Codable, Sendable {
        case text(TextBox)
        case note(String)
        case signature(Signature)
        case redaction(height: Double)

        var title: String {
            switch self {
            case .text: "Text"
            case .note: "Sticky Note"
            case .signature: "Signature"
            case .redaction: "Redaction"
            }
        }

        var isEmpty: Bool {
            switch self {
            case .text(let box): box.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .note(let text): text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            case .signature, .redaction: false
            }
        }

        var isRedaction: Bool {
            if case .redaction = self { return true }
            return false
        }
    }

    private(set) var id = UUID()
    let basis: PageAdjustments
    var x: Double
    var y: Double
    var width: Double
    var content: Content

    // Position is measured from the top left of the page as it looked at insertion.
    init(content: Content, at point: CGPoint, basis: PageAdjustments, width: Double = 0.42) {
        self.content = content
        self.basis = basis
        x = point.x
        y = point.y
        self.width = width
    }

    static func redaction(in normalizedRect: CGRect, basis: PageAdjustments) -> Self? {
        let rect = normalizedRect.standardized.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !rect.isEmpty, rect.width.isFinite, rect.height.isFinite else { return nil }
        return Self(content: .redaction(height: rect.height), at: rect.origin, basis: basis, width: rect.width)
    }
}

struct PageMarkupLayout: Sendable {
    let originalSize: CGSize
    let current: PageAdjustments

    var pageSize: CGSize { current.geometry(for: originalSize).bounds.size }
    var pageBounds: CGRect { CGRect(origin: .zero, size: pageSize) }

    func placement(for markup: PageMarkup) -> Placement {
        let basis = markup.basis.geometry(for: originalSize)
        let size = basis.bounds.size
        let width: CGFloat
        let height: CGFloat
        let textFits: Bool
        switch markup.content {
        case .text(let box):
            width = max(1, min(size.width, size.width * markup.width))
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(
                box.framesetter(), CFRange(), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil
            )
            let needed = max(box.size * 1.25, ceil(measured.height) + 2)
            height = min(needed, size.height)
            textFits = needed <= size.height
        case .note:
            width = min(size.width, 22)
            height = min(size.height, 22)
            textFits = true
        case .signature(let signature):
            width = min(size.width * markup.width, size.height * signature.aspectRatio)
            height = width / signature.aspectRatio
            textFits = true
        case .redaction(let fraction):
            width = size.width * markup.width
            height = size.height * fraction
            textFits = true
        }

        let x = min(max(markup.x * size.width, 0), max(size.width - width, 0))
        let top = min(max(markup.y * size.height, 0), max(size.height - height, 0))
        let rect = CGRect(x: x, y: size.height - top - height, width: width, height: height)
        let originalToBasis = basis.contentTransform(originalSize: originalSize)
        let originalToCurrent = current.geometry(for: originalSize).contentTransform(originalSize: originalSize)
        let toPage = originalToBasis.inverted().concatenating(originalToCurrent)
        let bounds = rect.applying(toPage).standardized
        let visible = markup.content.isRedaction ? pageBounds.intersects(bounds) : pageBounds.insetBy(dx: -0.01, dy: -0.01).contains(bounds)
        return Placement(rect: rect, transform: toPage, basisSize: size, outputBounds: bounds,
                         canDraw: visible && textFits,
                         textFits: textFits)
    }

    func visibleText(from markup: [PageMarkup]) -> [String] {
        markup.compactMap { mark in
            guard case .text(let box) = mark.content, !mark.content.isEmpty, placement(for: mark).canDraw else { return nil }
            return box.text
        }
    }

    func draw(_ markup: [PageMarkup], in context: CGContext, noteIcons: Bool = false) {
        for mark in markup where !mark.content.isRedaction {
            let position = placement(for: mark)
            guard position.canDraw, noteIcons || !mark.content.isEmpty else { continue }
            draw(mark.content, at: position, in: context, noteIcons: noteIcons)
        }
        for mark in markup where mark.content.isRedaction {
            let position = placement(for: mark)
            if position.canDraw { draw(mark.content, at: position, in: context, noteIcons: false) }
        }
    }

    func redactionBounds(in markup: [PageMarkup]) -> [CGRect] {
        markup.compactMap { mark in
            guard mark.content.isRedaction else { return nil }
            let position = placement(for: mark)
            guard position.canDraw else { return nil }
            return position.rect.insetBy(dx: -1, dy: -1).applying(position.transform).standardized.intersection(pageBounds)
        }
    }

    private func draw(_ content: PageMarkup.Content, at position: Placement, in context: CGContext, noteIcons: Bool) {
        context.saveGState()
        defer { context.restoreGState() }
        if content.isRedaction { context.clip(to: pageBounds) }
        context.concatenate(position.transform)
        switch content {
        case .text(let box):
            context.textMatrix = .identity
            let frame = CTFramesetterCreateFrame(box.framesetter(), CFRange(), CGPath(rect: position.rect, transform: nil), nil)
            CTFrameDraw(frame, context)
        case .signature(let signature):
            signature.draw(in: context, rect: position.rect)
        case .note where noteIcons:
            let rect = position.rect.insetBy(dx: 1, dy: 1)
            context.setFillColor(red: 1, green: 0.82, blue: 0.24, alpha: 1)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil))
            context.fillPath()
            context.setStrokeColor(gray: 0.2, alpha: 1)
            context.setLineWidth(1)
            for line in 0..<3 {
                let y = rect.minY + rect.height * (0.32 + Double(line) * 0.17)
                context.move(to: CGPoint(x: rect.minX + rect.width * 0.23, y: y))
                context.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.23, y: y))
            }
            context.strokePath()
        case .note:
            break
        case .redaction:
            context.setShouldAntialias(false)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(position.rect.insetBy(dx: -1, dy: -1))
        }
    }

    private static let signatureStampName = "ScanDeskSignature"
    private static let markupKind = PDFAnnotationKey(rawValue: "/ScanDeskMarkup")

    static func isSignatureStamp(_ annotation: PDFAnnotation) -> Bool {
        annotation.value(forAnnotationKey: markupKind) as? String == "signature"
            || annotation.stampName?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == signatureStampName
    }

    func annotations(from markup: [PageMarkup], flatten: Bool) -> [PDFAnnotation] {
        markup.compactMap { mark in
            let position = placement(for: mark)
            guard position.canDraw, !mark.content.isEmpty else { return nil }
            switch mark.content {
            case .note(let text):
                let note = PDFAnnotation(bounds: position.outputBounds, forType: .text, withProperties: nil)
                note.contents = text
                note.iconType = .comment
                return note
            case .text(let text) where !flatten:
                let annotation = MarkupAppearance(bounds: position.outputBounds, forType: .freeText, withProperties: nil)
                annotation.contents = text.text
                annotation.font = NSFont(name: "Helvetica", size: text.size) ?? .systemFont(ofSize: text.size)
                annotation.fontColor = NSColor(cgColor: text.ink.color) ?? .black
                annotation.color = .clear
                let border = PDFBorder()
                border.lineWidth = 0
                annotation.border = border
                annotation.render = { context in draw(mark.content, at: position, in: context, noteIcons: false) }
                return annotation
            case .signature where !flatten:
                let annotation = MarkupAppearance(bounds: position.outputBounds, forType: .stamp, withProperties: nil)
                annotation.stampName = Self.signatureStampName
                annotation.setValue("signature", forAnnotationKey: Self.markupKind)
                annotation.contents = "Signature"
                annotation.render = { context in draw(mark.content, at: position, in: context, noteIcons: false) }
                return annotation
            default:
                return nil
            }
        }
    }

    struct Placement {
        let rect: CGRect
        let transform: CGAffineTransform
        let basisSize: CGSize
        let outputBounds: CGRect
        let canDraw: Bool
        let textFits: Bool

        func moving(_ markup: PageMarkup, by pageDelta: CGSize) -> PageMarkup {
            let inverse = transform.inverted()
            let origin = CGPoint.zero.applying(inverse)
            let target = CGPoint(x: pageDelta.width, y: pageDelta.height).applying(inverse)
            var moved = markup
            moved.x = min(max((rect.minX + target.x - origin.x) / basisSize.width, 0), 1)
            moved.y = min(max((basisSize.height - rect.maxY - target.y + origin.y) / basisSize.height, 0), 1)
            return moved
        }
    }
}


// PDFKit writes the drawing below as the annotation's portable appearance stream.
private final class MarkupAppearance: PDFAnnotation {
    var render: ((CGContext) -> Void)?

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        if let render { render(context) } else { super.draw(with: box, in: context) }
    }
}
