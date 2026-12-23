import Darwin
import Foundation

/// One writer per installed app. Recovery files are private to the signed-in user.
final class DraftStore {
    struct Export: Codable {
        let filename: String?
        let byteCount: Int64
    }

    /// A PDF the user saved, and the pages it holds.
    struct SavedCopy: Codable {
        let path: String
        let byteCount: Int64
        let pages: [UUID]
    }

    struct Snapshot: Codable {
        let pages: [DocumentPage]
        let date: Date?
        let naming: ScanFilename
        let duplex: DuplexOrder
        let review: RedactionReview?
        var saved: Export? = nil
        var copies: [SavedCopy]? = nil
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

    /// Move an unreadable draft aside so the app can start empty. Its files are kept for the user.
    func setAsideDamagedDraft() throws -> URL {
        let files = FileManager.default
        let destination = directory.deletingLastPathComponent().appendingPathComponent(Self.damagedPrefix + UUID().uuidString)
        try files.createDirectory(at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var location = destination
        var policy = URLResourceValues()
        policy.isExcludedFromBackup = true
        try? location.setResourceValues(policy)
        for item in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where item.lastPathComponent != "draft.lock" {
            try files.moveItem(at: item, to: destination.appendingPathComponent(item.lastPathComponent))
        }
        return destination
    }

    static func damagedDrafts(beside directory: URL) -> [URL] {
        let parent = directory.deletingLastPathComponent()
        return ((try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(damagedPrefix) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static let damagedPrefix = "Damaged Draft "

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
