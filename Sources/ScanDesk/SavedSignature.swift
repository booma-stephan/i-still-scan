import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SavedSignatureStore: ObservableObject {
    @Published private(set) var signature: PageMarkup.Signature?
    @Published private(set) var loadError: String?
    private let folder: URL
    private var file: URL { folder.appendingPathComponent("signature.json") }

    init(folder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Scan Desk/Saved Signature", isDirectory: true)) {
        self.folder = folder
        do {
            let data = try Data(contentsOf: file)
            let saved = try JSONDecoder().decode(PageMarkup.Signature.self, from: data)
            guard saved.aspectRatio.isFinite, saved.aspectRatio > 0 else { throw CocoaError(.fileReadCorruptFile) }
            signature = saved
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // No signature has been saved yet.
        } catch {
            loadError = "Could not read the saved signature. You can draw or import a replacement."
        }
    }

    func save(_ signature: PageMarkup.Signature) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = folder.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: staged) }
        let data = try JSONEncoder().encode(signature)
        try data.write(to: staged, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        if files.fileExists(atPath: file.path) {
            _ = try files.replaceItemAt(file, withItemAt: staged, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: staged, to: file)
        }
        self.signature = signature
        loadError = nil
    }

    func remove() throws {
        do { try FileManager.default.removeItem(at: file) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
        signature = nil
        loadError = nil
    }
}

struct SavedSignatureSettings: View {
    @ObservedObject var store: SavedSignatureStore
    @State private var drawing = false
    @State private var importing = false
    @State private var confirmRemoval = false
    @State private var failure: String?

    var body: some View {
        Section("Saved Signature") {
            if let signature = store.signature {
                SignaturePreview(signature: signature)
                    .frame(height: 76)
                    .accessibilityLabel("Saved signature")
            } else if let message = store.loadError {
                Text(message).foregroundStyle(.secondary)
            } else {
                Text("Draw or import a signature to use it from Markup.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button(drawTitle) { drawing = true }
                    .popover(isPresented: $drawing) {
                        SignaturePad(initial: store.signature, actionTitle: "Save Signature") { signature, _ in
                            save(signature)
                            drawing = false
                        } cancel: {
                            drawing = false
                        }
                    }
                Button(store.signature == nil ? "Import Image…" : "Replace from Image…") { importing = true }
                if store.signature != nil || store.loadError != nil {
                    Button("Remove Saved Signature…", role: .destructive) { confirmRemoval = true }
                        .confirmationDialog("Remove the saved signature?", isPresented: $confirmRemoval,
                                            titleVisibility: .visible) {
                            Button("Remove Saved Signature", role: .destructive) {
                                do { try store.remove() } catch { failure = error.localizedDescription }
                            }
                            Button("Cancel", role: .cancel) {}
                        }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.png, .jpeg, .tiff]) { result in
            do { save(try PageMarkup.Signature(importing: result.get())) }
            catch { failure = error.localizedDescription }
        }
        .alert("Saved Signature", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private var drawTitle: String {
        switch store.signature?.artwork {
        case .drawing: "Edit Drawing…"
        case .bitmap: "Replace with Drawing…"
        case nil: "Draw Signature…"
        }
    }

    private func save(_ signature: PageMarkup.Signature) {
        do { try store.save(signature) } catch { failure = error.localizedDescription }
    }
}

extension PageMarkup.Signature {
    init(importing url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try self.init(contentsOf: url)
    }
}

struct SignaturePreview: View {
    let signature: PageMarkup.Signature

    var body: some View {
        Canvas { graphics, size in
            let width = min(max(size.width - 16, 1), max(size.height - 16, 1) * signature.aspectRatio)
            let height = width / signature.aspectRatio
            graphics.withCGContext { context in
                context.translateBy(x: 0, y: size.height)
                context.scaleBy(x: 1, y: -1)
                signature.draw(in: context, rect: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2,
                                                         width: width, height: height))
            }
        }
        .background(.white, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.25)) }
    }
}
