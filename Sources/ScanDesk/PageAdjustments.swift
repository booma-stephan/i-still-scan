import CoreGraphics
import Foundation

struct PageAdjustments: Hashable, Codable, Sendable {
    static let fullPage = CGRect(x: 0, y: 0, width: 1, height: 1)

    var quarterTurns = 0
    var deskew = 0.0
    private(set) var crop = fullPage

    func hash(into hasher: inout Hasher) {
        hasher.combine(quarterTurns)
        hasher.combine(deskew)
        hasher.combine(crop.minX)
        hasher.combine(crop.minY)
        hasher.combine(crop.width)
        hasher.combine(crop.height)
    }

    var isCropped: Bool { crop != Self.fullPage }
    var isOriginal: Bool { self == Self() }

    mutating func rotate(clockwise: Bool) {
        quarterTurns = (quarterTurns + (clockwise ? 1 : 3)) % 4
        crop = clockwise
            ? CGRect(x: crop.minY, y: 1 - crop.maxX, width: crop.height, height: crop.width)
            : CGRect(x: 1 - crop.maxY, y: crop.minX, width: crop.height, height: crop.width)
    }

    mutating func setCrop(_ rect: CGRect) {
        let clamped = rect.intersection(Self.fullPage)
        guard clamped.width >= 0.025, clamped.height >= 0.025 else { return }
        crop = clamped
    }

    var uncropped: Self {
        var copy = self
        copy.crop = Self.fullPage
        return copy
    }

    func geometry(for original: CGSize) -> Geometry {
        let canvas = quarterTurns.isMultiple(of: 2)
            ? original : CGSize(width: original.height, height: original.width)
        let bounds = CGRect(x: crop.minX * canvas.width, y: crop.minY * canvas.height,
                            width: crop.width * canvas.width, height: crop.height * canvas.height)
        let angle = -(CGFloat(quarterTurns) * 90 + deskew) * .pi / 180
        return Geometry(canvas: canvas, bounds: bounds, angle: angle)
    }

    struct Geometry {
        let canvas: CGSize
        let bounds: CGRect
        let angle: CGFloat

        func contentTransform(originalSize: CGSize) -> CGAffineTransform {
            CGAffineTransform(translationX: canvas.width / 2 - bounds.minX, y: canvas.height / 2 - bounds.minY)
                .rotated(by: angle)
                .translatedBy(x: -originalSize.width / 2, y: -originalSize.height / 2)
        }
    }
}
