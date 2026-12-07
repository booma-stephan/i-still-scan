import Darwin
import CoreTransferable
import Foundation
import UniformTypeIdentifiers

enum DocumentImport {
    struct DroppedFile: Transferable {
        let url: URL

        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation(importedContentType: .fileURL) { data in
                guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                return Self(url: url)
            }
        }
    }

    static let maxPages = 5_000
    static let maxFileBytes: Int64 = 512 * 1_024 * 1_024
    static let maxWorkspaceBytes: Int64 = 4 * 1_024 * 1_024 * 1_024

    static func storageUsed(in workspace: URL) throws -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        var failure: Error?
        guard let walker = FileManager.default.enumerator(at: workspace, includingPropertiesForKeys: keys, errorHandler: { _, error in
            failure = error
            return false
        }) else { throw CocoaError(.fileReadNoPermission) }
        var total: Int64 = 0
        for case let file as URL in walker {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true { total += Int64(values.fileSize ?? 0) }
        }
        if let failure { throw failure }
        return total
    }

    struct Limit: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// Keep a camera service file alive past the synchronous AppKit callback.
    final class CameraFile: Sendable {
        let url: URL
        let byteCount: Int64
        init(_ source: URL, remaining: Int64) throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("scandesk-camera-" + UUID().uuidString)
            byteCount = try Input.file(source).write(to: url, remaining: remaining)
        }
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    enum Input: Sendable {
        case file(URL)
        case camera(CameraFile, filename: String)
        case data(Data, filename: String)

        var filename: String {
            switch self {
            case .file(let url): url.lastPathComponent
            case .data(_, let filename), .camera(_, let filename): filename
            }
        }

        @discardableResult
        func write(to url: URL, remaining: Int64) throws -> Int64 {
            let limit = min(DocumentImport.maxFileBytes, remaining)
            func check(_ bytes: Int64) throws {
                guard bytes >= 0, bytes <= limit else { throw Limit("Import exceeds the file or document storage limit.") }
                if let free = try? url.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                   Int64(free) < bytes + 32 * 1_024 * 1_024 { throw CocoaError(.fileWriteOutOfSpace) }
            }
            switch self {
            case .camera(let lease, _): return try Input.file(lease.url).write(to: url, remaining: remaining)
            case .data(let data, _):
                try check(Int64(data.count))
                try data.write(to: url, options: .withoutOverwriting)
                return Int64(data.count)
            case .file(let source):
                guard source.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw CocoaError(.fileReadNoPermission, userInfo: [NSURLErrorKey: source]) }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? handle.close() }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnsupportedScheme) }
                try check(info.st_size)
                let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                if parent >= 0 {
                    defer { close(parent) }
                    if fclonefileat(fd, parent, url.lastPathComponent, UInt32(CLONE_NOOWNERCOPY)) == 0 {
                        let bytes = Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
                        guard bytes == info.st_size else {
                            try? FileManager.default.removeItem(at: url)
                            throw Limit("The source changed during import. Try again.")
                        }
                        return bytes
                    }
                }
                let outputFD = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                guard outputFD >= 0 else { throw CocoaError(.fileWriteUnknown) }
                let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
                do {
                    var written: Int64 = 0
                    while let chunk = try handle.read(upToCount: 1_024 * 1_024), !chunk.isEmpty {
                        try Task.checkCancellation()
                        written += Int64(chunk.count)
                        guard written <= info.st_size else { throw Limit("The source changed during import. Try again.") }
                        try output.write(contentsOf: chunk)
                    }
                    guard written == info.st_size else { throw Limit("The source changed during import. Try again.") }
                    try output.close()
                    return written
                } catch {
                    try? output.close()
                    try? FileManager.default.removeItem(at: url)
                    throw error
                }
            }
        }
    }

    struct Result: Sendable {
        let pages: [DocumentPage]
        let failures: [String]
    }

    static func load(_ urls: [URL], into workspace: URL) throws -> Result {
        try load(urls.map(Input.file), into: workspace)
    }

    static func load(_ inputs: [Input], into workspace: URL, pageLimit: Int = maxPages,
                     byteLimit: Int64 = maxWorkspaceBytes, progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> Result {
        let files = FileManager.default
        let directory = workspace.appendingPathComponent("Import-\(UUID().uuidString)")
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        var keepFiles = false
        defer { if !keepFiles { try? files.removeItem(at: directory) } }
        var pages: [DocumentPage] = []
        var failures: [String] = []
        guard inputs.count <= maxPages else { throw Limit("Select at most 5,000 files per import.") }
        var remaining = byteLimit
        for (index, input) in inputs.enumerated() {
            progress(index + 1, inputs.count)
            try Task.checkCancellation()
            let filename = input.filename as NSString
            let copy = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(filename.pathExtension)
            do {
                let bytes = try input.write(to: copy, remaining: remaining)
                let added = try DocumentPage.pages(at: copy, name: filename.deletingPathExtension, pageLimit: pageLimit - pages.count)
                pages.append(contentsOf: added)
                remaining -= bytes
            } catch {
                try? files.removeItem(at: copy)
                if error is CancellationError { throw error }
                if failures.count < 10 { failures.append("\(input.filename): " + error.localizedDescription) }
            }
        }
        try Task.checkCancellation()
        keepFiles = !pages.isEmpty
        return Result(pages: pages, failures: failures)
    }
}
