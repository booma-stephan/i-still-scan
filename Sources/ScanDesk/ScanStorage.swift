import AppKit
import Darwin
import SwiftUI

/// Working folders in the system temporary directory. The owner's process ID is in the name,
/// so the next launch can tell a crashed run's files from those of another open copy.
enum TemporaryFiles {
    private static let kinds = ["scandesk-ocr-", "scandesk-export-", "scandesk-drag-", "scandesk-camera-"]

    enum Kind: String { case ocr, export, drag, camera }

    static func url(_ kind: Kind) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("scandesk-\(kind.rawValue)-\(getpid())-\(UUID().uuidString)")
    }

    static func sweep(in directory: URL = FileManager.default.temporaryDirectory,
                      isRunning: (pid_t) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) {
        let files = FileManager.default
        let items = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in items {
            let name = url.lastPathComponent
            guard let kind = kinds.first(where: { name.hasPrefix($0) }),
                  let attributes = try? files.attributesOfItem(atPath: url.path),
                  attributes[.ownerAccountID] as? UInt32 == geteuid() else { continue }
            let rest = name.dropFirst(kind.count)
            if UUID(uuidString: String(rest)) != nil {
                // Written by 0.1.2 or earlier, without an owner.
                guard let modified = attributes[.modificationDate] as? Date, modified.timeIntervalSinceNow < -86400 else { continue }
            } else {
                let parts = rest.split(separator: "-", maxSplits: 1)
                guard parts.count == 2, let owner = pid_t(parts[0]), owner > 0, UUID(uuidString: String(parts[1])) != nil,
                      !isRunning(owner) else { continue }
            }
            try? files.removeItem(at: url)
        }
    }
}

/// What to do with scans on quit once a PDF of every page exists.
enum ExportedScansPolicy: String, CaseIterable {
    case ask, remove, keep

    static let key = "exportedScansOnQuit"

    var label: String {
        switch self {
        case .ask: "Ask"
        case .remove: "Remove Scans"
        case .keep: "Keep Scans"
        }
    }

    static func current(_ defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .ask
    }

    /// Returns false when the user chooses not to quit.
    @MainActor
    static func resolveOnQuit(_ document: ScanDocument, defaults: UserDefaults = .standard) -> Bool {
        guard document.everyPageIsInASavedPDF else { return true }
        switch current(defaults) {
        case .keep: return true
        case .remove: return document.removeStoredScans()
        case .ask: break
        }
        let count = document.pages.count
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Remove the scanned page?" : "Remove the \(count) scanned pages?"
        alert.informativeText = "Every page is in a PDF you saved. The scans in I Still Scan are separate copies. If you keep them, they stay on this Mac and open next time. Removing them can’t be undone. Your PDFs stay."
        alert.addButton(withTitle: "Keep Scans")
        alert.addButton(withTitle: "Remove Scans").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do this every time"
        let choice = alert.runModal()
        guard choice != .alertThirdButtonReturn else { return false }
        let remove = choice == .alertSecondButtonReturn
        if alert.suppressionButton?.state == .on {
            defaults.set((remove ? Self.remove : .keep).rawValue, forKey: key)
        }
        return remove ? document.removeStoredScans() : true
    }
}

struct ScanStorageSettings: View {
    @ObservedObject var document: ScanDocument
    @AppStorage(ExportedScansPolicy.key) private var policy = ExportedScansPolicy.ask
    @State private var bytes: Int64?
    @State private var confirmRemoval = false
    @State private var damagedToDelete: URL?

    var body: some View {
        Section("Stored Scans") {
            LabeledContent("On this Mac", value: summary)
            Text("Scans stay here after you quit and open next time, until you remove them or start a new document.")
                .font(.caption)
            Picker("When you quit after saving every page", selection: $policy) {
                ForEach(ExportedScansPolicy.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            Button("Remove Stored Scans…", role: .destructive) { confirmRemoval = true }
                .disabled(document.pages.isEmpty || !document.canRemoveStoredScans)
                .confirmationDialog("Remove the stored scans?", isPresented: $confirmRemoval, titleVisibility: .visible) {
                    Button("Remove Scans", role: .destructive) { document.removeStoredScans() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(document.everyPageIsInASavedPDF
                         ? "Every page is in a PDF you saved. This can’t be undone."
                         : "Some pages aren’t in a saved PDF. They will be lost. This can’t be undone.")
                }
            ForEach(document.damagedDrafts, id: \.self) { url in
                LabeledContent("Damaged document") {
                    HStack {
                        Button("Show Files") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("Delete…", role: .destructive) { damagedToDelete = url }
                    }
                }
            }
        }
        .confirmationDialog("Delete the damaged document?", isPresented: Binding(
            get: { damagedToDelete != nil }, set: { if !$0 { damagedToDelete = nil } }
        ), titleVisibility: .visible, presenting: damagedToDelete) { url in
            Button("Delete Files", role: .destructive) { document.deleteDamagedDraft(url) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its scans may not exist anywhere else. This can’t be undone.")
        }
        .task(id: document.pages.map(\.id)) { bytes = await document.storedBytes() }
    }

    private var summary: String {
        let count = document.pages.count
        let pages = count == 0 ? "No pages" : count == 1 ? "1 page" : "\(count) pages"
        guard let bytes, bytes > 0 else { return pages }
        return "\(pages), \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }
}
