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

    enum Input: Sendable {
        case file(URL)
        case data(Data, filename: String)

        var filename: String {
            switch self {
            case .file(let url): url.lastPathComponent
            case .data(_, let filename): filename
            }
        }

        func write(to url: URL) throws {
            switch self {
            case .file(let source):
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                try FileManager.default.copyItem(at: source, to: url)
            case .data(let data, _):
                try data.write(to: url)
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

    static func load(_ inputs: [Input], into workspace: URL) throws -> Result {
        let files = FileManager.default
        let directory = workspace.appendingPathComponent("Import-\(UUID().uuidString)")
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        var keepFiles = false
        defer { if !keepFiles { try? files.removeItem(at: directory) } }
        var pages: [DocumentPage] = []
        var failures: [String] = []
        for input in inputs {
            try Task.checkCancellation()
            let filename = input.filename as NSString
            let copy = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(filename.pathExtension)
            do {
                try input.write(to: copy)
                pages.append(contentsOf: try DocumentPage.pages(at: copy, name: filename.deletingPathExtension))
            } catch {
                try? files.removeItem(at: copy)
                failures.append(error.localizedDescription)
            }
        }
        try Task.checkCancellation()
        keepFiles = !pages.isEmpty
        return Result(pages: pages, failures: failures)
    }
}
