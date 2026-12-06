import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ContinuityCameraImport: NSObject, ObservableObject, @preconcurrency NSServicesMenuRequestor {
    typealias Receive = @MainActor ([DocumentImport.Input]) -> Bool
    fileprivate var receive: Receive?

    func readSelection(from pasteboard: NSPasteboard) -> Bool {
        guard let receive else { return false }
        self.receive = nil
        let inputs = Self.inputs(from: pasteboard)
        return !inputs.isEmpty && receive(inputs)
    }

    fileprivate static func accepts(_ type: NSPasteboard.PasteboardType) -> Bool {
        type == .pdf || type == .fileURL || UTType(type.rawValue)?.conforms(to: .image) == true
    }

    static func inputs(from pasteboard: NSPasteboard) -> [DocumentImport.Input] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            // An item can offer both a multipage PDF and a rendered image of its first page.
            if let data = item.data(forType: .pdf), !data.isEmpty {
                return .data(data, filename: "Camera Scan.pdf")
            }
            if let value = item.string(forType: .fileURL), let url = URL(string: value), url.isFileURL,
               let type = UTType(filenameExtension: url.pathExtension),
               type.conforms(to: .pdf) || type.conforms(to: .image) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                // Read before returning to AppKit, which owns the temporary file.
                if let data = try? Data(contentsOf: url), !data.isEmpty {
                    return .data(data, filename: url.lastPathComponent)
                }
            }
            for representation in item.types {
                guard let type = UTType(representation.rawValue), type.conforms(to: .image),
                      let filenameExtension = type.preferredFilenameExtension,
                      let data = item.data(forType: representation), !data.isEmpty else { continue }
                return .data(data, filename: "Camera Photo.\(filenameExtension)")
            }
            return nil
        }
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
        button.image = NSImage(systemSymbolName: "iphone", accessibilityDescription: nil)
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
            guard let window, let importer, let receive = prepare?(),
                  window.makeFirstResponder(self) else { return }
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
