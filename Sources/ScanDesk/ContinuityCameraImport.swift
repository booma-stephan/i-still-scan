import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ContinuityCameraImport: NSObject, ObservableObject, @preconcurrency NSServicesMenuRequestor {
    struct Receive {
        let ready: @MainActor () -> Bool
        let submit: @MainActor ([DocumentImport.Input]) -> Bool
        @MainActor func callAsFunction(_ inputs: [DocumentImport.Input]) -> Bool { ready() && submit(inputs) }
    }
    fileprivate var receive: Receive?

    func readSelection(from pasteboard: NSPasteboard) -> Bool {
        guard let receive else { return false }
        self.receive = nil
        guard receive.ready() else { return false }
        let inputs = Self.inputs(from: pasteboard)
        return receive.submit(inputs)
    }

    fileprivate static func accepts(_ type: NSPasteboard.PasteboardType) -> Bool {
        type == .pdf || type == .fileURL || UTType(type.rawValue)?.conforms(to: .image) == true
    }

    static func inputs(from pasteboard: NSPasteboard) -> [DocumentImport.Input] {
        var remaining = DocumentImport.maxFileBytes
        guard let items = pasteboard.pasteboardItems, items.count <= 100 else { return [] }
        var captures: [DocumentImport.Input] = []

        for item in items {
            let types = item.types.filter(Self.accepts)
            guard !types.isEmpty else { continue }

            // Prefer a complete PDF over an image representation of the first page.
            if let pdf = item.data(forType: .pdf), !pdf.isEmpty {
                guard Int64(pdf.count) <= remaining else { return [] }
                captures.append(.data(pdf, filename: "Camera Scan.pdf"))
                remaining -= Int64(pdf.count)
                continue
            }

            let url = item.string(forType: .fileURL).flatMap { URL(string: $0) }
                ?? item.data(forType: .fileURL).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            if let url, url.isFileURL,
               let file = try? DocumentImport.CameraFile(url, remaining: remaining) {
                let name = url.pathExtension.isEmpty ? "Camera Capture" : url.lastPathComponent
                captures.append(.camera(file, filename: name))
                remaining -= file.byteCount
                continue
            }

            let images = types.lazy.compactMap { representation -> (type: UTType, data: Data)? in
                guard let type = UTType(representation.rawValue), type.conforms(to: .image),
                      let data = item.data(forType: representation), !data.isEmpty else { return nil }
                return (type, data)
            }
            guard let image = images.first, Int64(image.data.count) <= remaining else { return [] }
            let name = image.type.preferredFilenameExtension.map { "Camera Photo.\($0)" } ?? "Camera Photo"
            captures.append(.data(image.data, filename: name))
            remaining -= Int64(image.data.count)
        }

        return captures
    }

    @objc fileprivate func showHelp() {
        NSWorkspace.shared.open(URL(string: "https://support.apple.com/en-us/102332")!)
    }
}

struct ContinuityCameraButton: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let importer: ContinuityCameraImport
    var isWorkspaceRow = false
    let prepare: () -> ContinuityCameraImport.Receive?

    func makeNSView(context: Context) -> CameraButton {
        let button = CameraButton(frame: .zero)
        button.title = "Import from iPhone or iPad"
        button.image = ScanDeskStyle.toolbarImage("iphone")
        button.imagePosition = .imageOnly
        button.isBordered = false
        // The workspace supplies the visible label. This native control handles focus and Continuity Camera.
        button.isTransparent = isWorkspaceRow
        if isWorkspaceRow { button.focusRingType = .exterior }
        button.target = button
        button.action = #selector(CameraButton.showImportMenu)
        button.setAccessibilityLabel(button.title)
        button.toolTip = "Take a photo or scan documents with a nearby iPhone or iPad"
        return button
    }

    func updateNSView(_ button: CameraButton, context: Context) {
        button.isEnabled = isEnabled
        button.importer = importer
        button.prepare = prepare
    }

    final class CameraButton: NSButton {
        weak var importer: ContinuityCameraImport?
        var prepare: (() -> ContinuityCameraImport.Receive?)?

        override var acceptsFirstResponder: Bool { true }

        override func validRequestor(
            forSendType sendType: NSPasteboard.PasteboardType?,
            returnType: NSPasteboard.PasteboardType?
        ) -> Any? {
            if let importer, importer.receive != nil, sendType?.rawValue.isEmpty != false,
               let returnType, ContinuityCameraImport.accepts(returnType) {
                return importer
            }
            return super.validRequestor(forSendType: sendType, returnType: returnType)
        }

        @objc func showImportMenu() {
            guard let window, let importer, let receive = prepare?() else { return }
            if !window.isKeyWindow { window.makeKey() }
            guard window.makeFirstResponder(self) else { return }
            let point = convert(NSPoint(x: bounds.minX, y: isFlipped ? bounds.maxY : bounds.minY), to: nil)
            guard let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ) else { return }

            importer.receive = receive
            let menu = NSMenu()
            let help = NSMenuItem(title: "Continuity Camera Help",
                                  action: #selector(ContinuityCameraImport.showHelp), keyEquivalent: "")
            help.target = importer
            menu.addItem(help)
            // AppKit inserts the available nearby-device actions for the active requestor.
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }
}
