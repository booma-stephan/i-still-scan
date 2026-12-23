import Foundation
import ImageIO

struct ScanDelivery {
    struct Stamp: Equatable {
        let inode: UInt64
        let size: Int
        let modified: Date
    }

    struct Entry {
        let url: URL
        let created: Date
        let stamp: Stamp
    }

    struct Accepted {
        let entry: Entry
        let frames: Int
        let snapshot: URL
    }

    private(set) var deliveries: [Accepted] = []
    private var latest: [URL: Accepted] = [:]
    private(set) var ambiguous = false
    private var bytesReceived: Int64 = 0
    private var framesReceived = 0
    var orderedSnapshots: [URL] {
        deliveries.sorted {
            if $0.entry.created != $1.entry.created { return $0.entry.created < $1.entry.created }
            if $0.entry.url == $1.entry.url { return $0.entry.stamp.modified < $1.entry.stamp.modified }
            return $0.entry.url.lastPathComponent.localizedStandardCompare($1.entry.url.lastPathComponent) == .orderedAscending
        }.map(\.snapshot)
    }

    /// True when the folder holds a scan that never reached the document.
    func hasUnreceivedScans(in directory: URL) -> Bool {
        Self.candidates(in: directory).contains { latest[$0.url]?.entry.stamp != $0.stamp }
    }

    static func entry(_ url: URL) -> Entry? {
        guard url.isFileURL, let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let inode = attrs[.systemFileNumber] as? NSNumber, let bytes = attrs[.size] as? Int,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return Entry(url: url.standardizedFileURL, created: attrs[.creationDate] as? Date ?? modified,
                     stamp: Stamp(inode: inode.uint64Value, size: bytes, modified: modified))
    }

    static func candidates(in directory: URL) -> [Entry] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter { ["tif", "tiff"].contains($0.pathExtension.lowercased()) }.compactMap(entry)
    }

    /// Treat a rewritten path as a new delivery unless we can verify its previous frames.
    private static func preservesFrames(from old: Accepted, in current: CGImageSource) -> Bool {
        guard let original = CGImageSourceCreateWithURL(old.snapshot as CFURL, nil) else { return false }
        return (0..<old.frames).allSatisfy { frame in
            autoreleasepool {
                for image in [original, current] {
                    guard let info = CGImageSourceCopyPropertiesAtIndex(image, frame, nil) as? [CFString: Any],
                          let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
                          w > 0, h > 0, w <= 16_000_000 / h else { return false }
                }
                guard let a = CGImageSourceCreateImageAtIndex(original, frame, nil),
                      let b = CGImageSourceCreateImageAtIndex(current, frame, nil),
                      a.width == b.width, a.height == b.height, a.bitmapInfo == b.bitmapInfo,
                      a.bitsPerComponent == b.bitsPerComponent, a.bitsPerPixel == b.bitsPerPixel,
                      a.bytesPerRow == b.bytesPerRow, a.colorSpace == b.colorSpace,
                      let before = a.dataProvider?.data, let after = b.dataProvider?.data else { return false }
                return CFEqual(before, after)
            }
        }
    }

    mutating func receive(_ entry: Entry, into workspace: URL, final: Bool,
                          byteLimit: Int64 = DocumentImport.maxWorkspaceBytes, pageLimit: Int = DocumentImport.maxPages) throws -> (URL, URL?)? {
        let previous = latest[entry.url]
        guard previous?.entry.stamp != entry.stamp else { return nil }
        guard entry.stamp.size <= DocumentImport.maxFileBytes else { throw DocumentImport.Limit("Scanner file exceeds the intake limit.") }
        guard let source = CGImageSourceCreateWithURL(entry.url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              (1...DocumentImport.maxPages).contains(CGImageSourceGetCount(source)),
              (0..<CGImageSourceGetCount(source)).allSatisfy({ CGImageSourceGetStatusAtIndex(source, $0) == .statusComplete }) else {
            if final { throw ScanDeskError.unreadable(entry.url.lastPathComponent) }
            return nil
        }
        let frames = CGImageSourceGetCount(source)
        let grows = previous.map {
            $0.entry.stamp.inode == entry.stamp.inode && frames > $0.frames
                && Self.preservesFrames(from: $0, in: source)
        } ?? false
        let addedFrames = frames - (grows ? previous?.frames ?? 0 : 0)
        let bytes = Int64(entry.stamp.size)
        guard framesReceived + addedFrames <= pageLimit, bytes <= byteLimit - bytesReceived else {
            throw DocumentImport.Limit("Scanner intake limit reached. Review the received pages and start a new document.")
        }
        let snapshot = workspace.appendingPathComponent("Captured-" + UUID().uuidString + ".tiff")
        // The driver can keep writing or reuse the same filename. Keep its file separate from the draft.
        _ = try DocumentImport.Input.file(entry.url).write(to: snapshot, remaining: DocumentImport.maxFileBytes)
        guard Self.entry(entry.url)?.stamp == entry.stamp else {
            try? FileManager.default.removeItem(at: snapshot)
            if final { throw DocumentImport.Limit("The scanner was still writing when it reported completion.") }
            return nil
        }
        let next = Accepted(entry: entry, frames: frames, snapshot: snapshot)
        var replaces: URL?
        if let previous {
            if grows {
                replaces = previous.snapshot
                deliveries.removeAll { $0.snapshot == previous.snapshot }
            } else {
                // Both complete versions remain available for manual review.
                ambiguous = true
            }
        }
        framesReceived += addedFrames
        bytesReceived += bytes - (grows ? Int64(previous?.entry.stamp.size ?? 0) : 0)
        latest[entry.url] = next
        deliveries.append(next)
        return (snapshot, replaces)
    }
}
