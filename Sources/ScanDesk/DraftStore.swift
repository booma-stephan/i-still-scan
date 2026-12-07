import Darwin
import Foundation

/// One writer per installed app. Recovery files are private to the signed-in user.
final class DraftStore {
    struct Export: Codable {
        let filename: String?
        let byteCount: Int64
    }

    struct Snapshot: Codable {
        let pages: [DocumentPage]
        let date: Date?
        let naming: ScanFilename
        let duplex: DuplexOrder
        let review: RedactionReview?
        var saved: Export? = nil
    }

    let directory: URL
    private let lock: Int32
    private var manifest: URL { directory.appendingPathComponent("Document.plist") }

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var location = directory
        var policy = URLResourceValues()
        policy.isExcludedFromBackup = true
        try location.setResourceValues(policy)
        let fd = open(directory.appendingPathComponent("draft.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw POSIXError(.EBUSY) }
        lock = fd
    }

    deinit { close(lock) }

    static func sweepTemporaryFiles() {
        let fm = FileManager.default
        let prefixes = ["scandesk-ocr-", "scandesk-export-", "scandesk-drag-", "scandesk-camera-"]
        let items = (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in items {
            let name = url.lastPathComponent
            guard let prefix = prefixes.first(where: { name.hasPrefix($0) }),
                  UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  attrs[.ownerAccountID] as? UInt32 == geteuid(),
                  let modified = attrs[.modificationDate] as? Date, modified.timeIntervalSinceNow < -86400 else { continue }
            try? fm.removeItem(at: url)
        }
    }

    func read() throws -> Snapshot? {
        guard FileManager.default.fileExists(atPath: manifest.path) else { return nil }
        let bytes = try manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard bytes <= 256 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let snapshot = try PropertyListDecoder().decode(Snapshot.self, from: Data(contentsOf: manifest))
        let prefix = directory.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard snapshot.pages.count <= DocumentImport.maxPages, snapshot.duplex.hasValidCursor,
              snapshot.pages.allSatisfy({ page in
                  let edits = page.adjustments
                  return (0...3).contains(edits.quarterTurns) && edits.deskew.isFinite && PageAdjustments.fullPage.contains(edits.crop)
                      && edits.crop.width >= 0.025 && edits.crop.height >= 0.025
              }), Set(snapshot.pages.map(\.id)).count == snapshot.pages.count,
              Set(snapshot.pages.map(\.file)).allSatisfy({ file in
                  file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(prefix)
                      && FileManager.default.isReadableFile(atPath: file.path)
              }) else { throw CocoaError(.fileReadCorruptFile) }
        return snapshot
    }

    func save(_ snapshot: Snapshot) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(snapshot)
        guard data.count <= 256 * 1024 * 1024 else { throw DocumentImport.Limit("Recovery metadata exceeds the draft limit.") }
        try data.write(to: manifest, options: .atomic)
    }
}
