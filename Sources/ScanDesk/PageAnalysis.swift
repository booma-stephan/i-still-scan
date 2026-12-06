import Foundation
import PDFKit
import Vision

enum PageAnalysis {
    static func crop(for page: DocumentPage) throws -> CGRect? {
        let image = try page.render(maxPixels: 1_300)
        let request = VNDetectDocumentSegmentationRequest()
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.first?.boundingBox
    }

    static func deskew(for page: DocumentPage) throws -> Double? {
        let image = try page.render(maxPixels: 850)
        if let angle = try withGrayPixels(image, name: page.name, measureTilt) { return angle }
        let edges = VNDetectDocumentSegmentationRequest()
        try VNImageRequestHandler(cgImage: image).perform([edges])
        guard let rectangle = edges.results?.first else { return nil }
        let rise = (rectangle.bottomRight.y - rectangle.bottomLeft.y) * CGFloat(image.height)
        let run = (rectangle.bottomRight.x - rectangle.bottomLeft.x) * CGFloat(image.width)
        guard run > 0 else { return nil }
        let degrees = atan2(rise, run) * 180 / .pi
        return abs(degrees) <= 12 ? degrees : nil
    }

    private static func measureTilt(_ gray: GrayPixels) -> Double? {
        let marginX = max(gray.width / 25, 2)
        let marginY = max(gray.height / 25, 2)
        guard gray.width > 2 * marginX, gray.height > 2 * marginY else { return nil }
        // Text baselines and rules align many dark-to-light edges at the same height.
        // Leave the outer margin out so a scanner border cannot dominate the measurement.
        var points: [(x: Double, y: Double)] = []
        let step = max(gray.width, gray.height) > 500 ? 2 : 1
        for y in stride(from: marginY, to: gray.height - marginY, by: step) {
            for x in stride(from: marginX, to: gray.width - marginX, by: step) {
                let pixel = gray[x, y]
                if pixel < 220, gray[x, y + 2] - pixel > 35 {
                    points.append((Double(x - gray.width / 2), Double(y)))
                }
            }
        }
        guard points.count >= 40 else { return nil }

        let padding = gray.width / 8 + 4
        func score(_ angle: Double) -> Double {
            let slope = tan(angle * .pi / 180)
            var rows = Array(repeating: 0.0, count: gray.height + padding * 2)
            for point in points {
                let row = point.y - slope * point.x + Double(padding)
                let index = Int(row)
                let fraction = row - Double(index)
                rows[index] += 1 - fraction
                rows[index + 1] += fraction
            }
            return rows.reduce(0) { $0 + $1 * $1 }
        }

        let coarse = (-24...24).map { Double($0) / 2 }
            .map { (angle: $0, score: score($0)) }
        guard let best = coarse.max(by: { $0.score < $1.score }),
              let distant = coarse.filter({ abs($0.angle - best.angle) >= 2 })
                .max(by: { $0.score < $1.score }),
              best.score > distant.score * 1.035 else { return nil }
        let fine = (-4...4).map { best.angle + Double($0) / 10 }
            .filter { abs($0) <= 12 }
            .map { (angle: $0, score: score($0)) }
        let angle = fine.max(by: { $0.score < $1.score })?.angle ?? best.angle
        // Bitmap rows run downward, so a rising line calls for a clockwise correction.
        return abs(angle) < 0.2 ? 0 : -angle
    }

    static func isLikelyBlank(_ page: DocumentPage) throws -> Bool {
        guard page.markup.isEmpty else { return false }
        if case .pdf(let number) = page.content,
           let text = PDFDocument(url: page.file)?.page(at: number - 1)?.string,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        let image = try page.render(maxPixels: 900)
        return try withGrayPixels(image, name: page.name, measureBlank)
    }

    private static func measureBlank(_ gray: GrayPixels) -> Bool {
        let width = gray.width
        let height = gray.height
        guard width >= 24, height >= 24 else { return false }
        var histogram = Array(repeating: 0, count: 256)
        for y in 0..<height {
            for x in 0..<width { histogram[gray[x, y]] += 1 }
        }
        var lightPixels = 0
        let paper = histogram.indices.reversed().first { level in
            lightPixels += histogram[level]
            return lightPixels >= width * height / 5
        } ?? 0
        guard paper >= 215 else { return false }

        // Allow isolated dust, but keep pages with even a small cluster of marks.
        let threshold = min(paper - 24, 231)
        let maxMarks = max(6, width * height / 5_000)
        var marks = 0
        var tiles = Array(repeating: 0, count: 64 * 64)
        for y in 0..<height {
            for x in 0..<width where gray[x, y] < threshold {
                marks += 1
                let tile = (y * 64 / height) * 64 + x * 64 / width
                tiles[tile] += 1
                if marks > maxMarks || tiles[tile] >= 5 { return false }
            }
        }
        return true
    }

    private struct GrayPixels {
        let data: UnsafePointer<UInt8>
        let width: Int
        let height: Int
        let stride: Int

        subscript(x: Int, y: Int) -> Int { Int(data[y * stride + x]) }
    }

    private static func withGrayPixels<Result>(_ image: CGImage, name: String,
                                               _ analyze: (GrayPixels) -> Result) throws -> Result {
        let width = image.width
        let height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = context.data else { throw ScanDeskError.unreadable(name) }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        let buffer = GrayPixels(data: UnsafePointer(data.assumingMemoryBound(to: UInt8.self)),
                                width: width, height: height, stride: context.bytesPerRow)
        return withExtendedLifetime(context) { analyze(buffer) }
    }
}
