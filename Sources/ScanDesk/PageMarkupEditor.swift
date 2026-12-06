import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class PageMarkupSession {
    enum Tool {
        case select, text, note, signature(PageMarkup.Signature), redact

        var instruction: String {
            switch self {
            case .select: "Drag a mark to move it. Double-click to edit text or a note."
            case .text: "Click the page and start typing."
            case .note: "Click the page to place a sticky note."
            case .signature: "Click the page to place the signature."
            case .redact: "Drag across an area to redact it in the exported copy."
            }
        }

        enum Kind { case select, text, note, signature, redact }

        var kind: Kind {
            switch self {
            case .select: .select
            case .text: .text
            case .note: .note
            case .signature: .signature
            case .redact: .redact
            }
        }

        var isPlacing: Bool { kind != .select }
    }

    let page: DocumentPage
    var draft: [PageMarkup]
    var preview: (image: CGImage, layout: PageMarkupLayout)?
    var previewFailed = false
    var tool = Tool.select
    var selection: UUID?
    var editing: UUID?
    var error: String?

    init(page: DocumentPage) {
        self.page = page
        draft = page.markup
    }

    var selected: PageMarkup? { selection.flatMap(mark) }
    var finished: [PageMarkup] { draft.filter { !$0.content.isEmpty } }
    var hasOverflow: Bool {
        guard let layout = preview?.layout else { return false }
        return finished.contains { !layout.placement(for: $0).textFits }
    }

    func mark(_ id: UUID) -> PageMarkup? { draft.first { $0.id == id } }

    func update(_ id: UUID, _ change: (inout PageMarkup) -> Void) {
        guard let index = draft.firstIndex(where: { $0.id == id }) else { return }
        change(&draft[index])
    }

    func choose(_ next: Tool) {
        editing = nil
        selection = nil
        tool = next
    }

    func select(_ mark: PageMarkup?, edit: Bool = false) {
        tool = .select
        selection = mark?.id
        if let mark, edit {
            switch mark.content {
            case .text, .note: editing = mark.id
            case .signature, .redaction: editing = nil
            }
        } else {
            editing = nil
        }
    }

    func place(at point: CGPoint) {
        guard let layout = preview?.layout else { return }
        let mark: PageMarkup
        switch tool {
        case .select, .redact: return
        case .text: mark = PageMarkup(content: .text(.init()), at: point, basis: layout.current)
        case .note: mark = PageMarkup(content: .note(""), at: point, basis: layout.current)
        case .signature(let signature):
            mark = PageMarkup(content: .signature(signature), at: point, basis: layout.current, width: 0.32)
        }
        draft.append(mark)
        select(mark, edit: true)
    }

    func redact(_ normalizedRect: CGRect) {
        guard let layout = preview?.layout,
              let mark = PageMarkup.redaction(in: normalizedRect, basis: layout.current) else { return }
        draft.append(mark)
        selection = mark.id
    }

    func removeSelected() {
        guard let selection else { return }
        draft.removeAll { $0.id == selection }
        self.selection = nil
        editing = nil
    }

    func moveToCenter(_ mark: PageMarkup) {
        guard let layout = preview?.layout else { return }
        let origin = layout.placement(for: mark)
        update(mark.id) {
            $0 = origin.moving(mark, by: CGSize(width: layout.pageBounds.midX - origin.outputBounds.midX,
                                               height: layout.pageBounds.midY - origin.outputBounds.midY))
        }
    }

    func loadPreview() async {
        let page = page
        let worker = Task.detached(priority: .userInitiated) { try page.markupPreview(maxPixels: 1_500) }
        do {
            let loaded = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { preview = loaded }
        } catch {
            if !Task.isCancelled {
                previewFailed = true
                self.error = error.localizedDescription
            }
        }
    }
}

struct WorkspaceMarkupTools: View {
    private enum Popup { case signature, format }

    let session: PageMarkupSession
    @ObservedObject var signatures: SavedSignatureStore
    @State private var popup: Popup?
    @State private var importingSignature = false
    @State private var saveImportedSignature = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tools(labels: true)
            tools(labels: false)
        }
        .controlSize(.small)
        .padding(3)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Markup tools")
        .popover(isPresented: Binding(get: { popup != nil }, set: { if !$0 { popup = nil } }), arrowEdge: .bottom) {
            switch popup {
            case .signature:
                SignaturePad(saveTitle: signatures.signature == nil ? "Save for reuse" : "Replace saved signature") { signature, save in
                    acceptSignature(signature, save: save)
                    popup = nil
                } cancel: {
                    popup = nil
                }
            case .format:
                if let mark = session.selected {
                    MarkupProperties(session: session, mark: mark) {
                        popup = nil
                        session.select(mark, edit: true)
                    }
                }
            case nil:
                EmptyView()
            }
        }
        .fileImporter(isPresented: $importingSignature, allowedContentTypes: [.png, .jpeg, .tiff]) { result in
            do { acceptSignature(try PageMarkup.Signature(importing: result.get()), save: saveImportedSignature) }
            catch { session.error = error.localizedDescription }
        }
        .disabled(session.preview == nil)
    }

    private func tools(labels: Bool) -> some View {
        HStack(spacing: 3) {
            tool("Select", icon: "cursorarrow", labels: labels, active: session.tool.kind == .select) {
                session.choose(.select)
            }
            tool("Text", icon: "textformat", labels: labels, active: session.tool.kind == .text) {
                session.choose(.text)
            }
            tool("Note", icon: "note.text", labels: labels, active: session.tool.kind == .note) {
                session.choose(.note)
            }
            Menu {
                if let signature = signatures.signature {
                    Button("Use Saved Signature") { session.choose(.signature(signature)) }
                    Divider()
                }
                Button("Draw Signature…") { popup = .signature }
                Button("Import Signature Image…") {
                    saveImportedSignature = false
                    importingSignature = true
                }
                Button(signatures.signature == nil ? "Import and Save Signature…" : "Import and Replace Saved Signature…") {
                    saveImportedSignature = true
                    importingSignature = true
                }
                Divider()
                SettingsLink { Text("Signature Settings…") }
            } label: {
                toolLabel("Sign", icon: "signature", labels: labels)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Signature")
            .help("Add a signature")
            .background {
                if case .signature = session.tool {
                    RoundedRectangle(cornerRadius: 5).fill(ScanDeskStyle.accent(colorScheme).opacity(0.18))
                }
            }

            tool("Redact", icon: "rectangle.fill", labels: labels, active: session.tool.kind == .redact) {
                session.choose(.redact)
            }

            if session.tool.isPlacing, session.tool.kind != .redact {
                tool("Place at Center", icon: "scope", labels: false) {
                    session.place(at: CGPoint(x: 0.5, y: 0.5))
                }
            } else if !session.draft.isEmpty {
                Divider().frame(height: 16)
                Menu {
                    ForEach(Array(session.draft.enumerated()), id: \.element.id) { index, mark in
                        Button("\(index + 1). \(mark.content.title)") { session.select(mark) }
                    }
                } label: {
                    toolLabel("Markup items", icon: "list.bullet", labels: false)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Markup items")
                .help("Select a mark")

                if session.selected != nil {
                    if session.selected?.content.isRedaction != true {
                        tool("Format Markup", icon: "slider.horizontal.3", labels: false) { popup = .format }
                    }
                    tool("Remove Markup", icon: "trash", labels: false) { session.removeSelected() }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func tool(_ title: String, icon: String, labels: Bool, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            toolLabel(title, icon: icon, labels: labels)
                .padding(.horizontal, 4)
                .frame(minHeight: 20)
                .background(active ? ScanDeskStyle.accent(colorScheme).opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(title)
    }

    @ViewBuilder
    private func toolLabel(_ title: String, icon: String, labels: Bool) -> some View {
        if labels {
            Label(title, systemImage: icon).labelStyle(.titleAndIcon)
        } else {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        }
    }

    private func acceptSignature(_ signature: PageMarkup.Signature, save: Bool) {
        if save {
            do { try signatures.save(signature) }
            catch { session.error = "Could not save your signature. " + error.localizedDescription }
        }
        session.choose(.signature(signature))
    }
}

struct WorkspaceMarkupPreview: View {
    let session: PageMarkupSession
    @State private var dragOriginal: PageMarkup?
    @State private var redactionDraft: CGRect?
    @FocusState private var focusedText: UUID?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let preview = session.preview {
                    let page = preview.layout.pageSize
                    let inset = ScanDeskStyle.roomy * 2
                    let scale = min(max(proxy.size.width - inset, 1) / page.width,
                                    max(proxy.size.height - inset, 1) / page.height)
                    Image(decorative: preview.image, scale: 1, orientation: .up)
                        .resizable()
                        .frame(width: page.width * scale, height: page.height * scale)
                        .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 5)
                        .overlay(alignment: .topLeading) {
                            pageOverlay(layout: preview.layout, scale: scale)
                        }
                } else if session.previewFailed {
                    ScanDeskPreviewState.unavailable
                } else {
                    ProgressView().accessibilityLabel("Loading page for markup")
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .task(id: session.page.id) { await session.loadPreview() }
        .alert("Markup", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) {
            Button("OK") { session.error = nil }
        } message: {
            Text(session.error ?? "")
        }
    }

    private func pageOverlay(layout: PageMarkupLayout, scale: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { graphics, size in
                graphics.withCGContext { context in
                    context.translateBy(x: 0, y: size.height)
                    context.scaleBy(x: scale, y: -scale)
                    layout.draw(session.draft.filter { mark in
                        if case .text = mark.content { return mark.id != session.editing }
                        return true
                    }, in: context, noteIcons: true)
                }
                if let mark = session.selected {
                    let rect = previewRect(for: mark, layout: layout, scale: scale)
                    graphics.stroke(Path(rect.insetBy(dx: -1, dy: -1)), with: .color(.accentColor),
                                    style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
                if let redactionDraft {
                    let outline = Path(redactionDraft)
                    graphics.fill(outline, with: .color(.black.opacity(0.55)))
                    graphics.stroke(outline, with: .color(.accentColor), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }
            .contentShape(Rectangle())
            .gesture(SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture()).onEnded { event in
                switch event {
                case .first(let tap): handleTap(tap.location, double: true, layout: layout, scale: scale)
                case .second(let tap): handleTap(tap.location, double: false, layout: layout, scale: scale)
                }
            })
            .simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { event in
                if session.tool.kind == .redact {
                    redactionDraft = dragRect(event, layout: layout, scale: scale)
                    return
                }
                guard !session.tool.isPlacing else { return }
                if dragOriginal == nil {
                    dragOriginal = hit(at: event.startLocation, layout: layout, scale: scale)
                    session.select(dragOriginal)
                }
                guard let original = dragOriginal else { return }
                session.update(original.id) {
                    $0 = layout.placement(for: original).moving(
                        original, by: CGSize(width: event.translation.width / scale, height: -event.translation.height / scale)
                    )
                }
            }.onEnded { event in
                defer { dragOriginal = nil; redactionDraft = nil }
                guard session.tool.kind == .redact else { return }
                let rect = dragRect(event, layout: layout, scale: scale)
                guard rect.width >= 4, rect.height >= 4 else { return }
                let width = layout.pageSize.width * scale
                let height = layout.pageSize.height * scale
                session.redact(CGRect(x: rect.minX / width, y: rect.minY / height,
                                      width: rect.width / width, height: rect.height / height))
            })
            .accessibilityLabel("Page markup canvas")

            if let id = session.editing, let mark = session.mark(id) {
                let rect = previewRect(for: mark, layout: layout, scale: scale)
                switch mark.content {
                case .text(let box):
                    let height = max(26, rect.height + 8)
                    let width = max(32, rect.width)
                    textEditor(id: id, label: "Text on page")
                        .focused($focusedText, equals: id)
                        .task(id: id) { focusedText = id }
                        .font(.system(size: max(8, box.size * scale)))
                        .foregroundStyle(Color(cgColor: box.ink.color))
                        .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 3))
                        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.tint) }
                        .frame(width: width, height: height)
                        .position(x: rect.minX + width / 2, y: rect.minY + height / 2)
                case .note:
                    noteEditor(id: id, near: rect, pageWidth: layout.pageSize.width * scale)
                case .signature, .redaction:
                    EmptyView()
                }
            }
        }
    }

    private func dragRect(_ event: DragGesture.Value, layout: PageMarkupLayout, scale: CGFloat) -> CGRect {
        CGRect(x: event.startLocation.x, y: event.startLocation.y,
               width: event.translation.width, height: event.translation.height).standardized
            .intersection(CGRect(origin: .zero, size: CGSize(width: layout.pageSize.width * scale,
                                                            height: layout.pageSize.height * scale)))
    }

    private func noteEditor(id: UUID, near marker: CGRect, pageWidth: CGFloat) -> some View {
        let width: CGFloat = 240
        let height: CGFloat = 144
        let gap: CGFloat = 8
        let x = min(max(marker.midX, width / 2), max(width / 2, pageWidth - width / 2))
        let y = marker.minY >= height + gap ? marker.minY - gap - height / 2 : marker.maxY + gap + height / 2
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sticky Note").font(.headline)
                Spacer()
                Button("Close Note", systemImage: "xmark") { session.editing = nil }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Close note")
            }
            textEditor(id: id, label: "Sticky note")
                .focused($focusedText, equals: id)
                .task(id: id) { focusedText = id }
                .font(.body)
                .padding(4)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
        }
        .padding(10)
        .frame(width: width, height: height)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        .position(x: x, y: y)
    }

    private func textEditor(id: UUID, label: String) -> some View {
        TextEditor(text: Binding(get: {
            switch session.mark(id)?.content {
            case .text(let box): return box.text
            case .note(let text): return text
            default: return ""
            }
        }, set: { value in
            let text = String(value.prefix(4_000))
            session.update(id) { mark in
                switch mark.content {
                case .text(var box): box.text = text; mark.content = .text(box)
                case .note: mark.content = .note(text)
                case .signature, .redaction: break
                }
            }
        }))
        .scrollContentBackground(.hidden)
        .accessibilityLabel(label)
        .onExitCommand { session.editing = nil }
    }

    private func previewRect(for mark: PageMarkup, layout: PageMarkupLayout, scale: CGFloat) -> CGRect {
        let rect = layout.placement(for: mark).outputBounds
        return CGRect(x: rect.minX * scale, y: (layout.pageSize.height - rect.maxY) * scale,
                      width: rect.width * scale, height: rect.height * scale)
    }

    private func hit(at point: CGPoint, layout: PageMarkupLayout, scale: CGFloat) -> PageMarkup? {
        session.draft.reversed().first {
            previewRect(for: $0, layout: layout, scale: scale).insetBy(dx: -4, dy: -4).contains(point)
        }
    }

    private func handleTap(_ point: CGPoint, double: Bool, layout: PageMarkupLayout, scale: CGFloat) {
        if session.tool.isPlacing {
            let size = layout.pageSize
            session.place(at: CGPoint(x: point.x / scale / size.width, y: point.y / scale / size.height))
        } else {
            let mark = hit(at: point, layout: layout, scale: scale)
            session.select(mark, edit: double)
        }
    }
}

private struct MarkupProperties: View {
    let session: PageMarkupSession
    let mark: PageMarkup
    let editNote: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(mark.content.title).font(.headline)
            if let mark = session.mark(mark.id) {
                switch mark.content {
                case .text(let box):
                    Stepper(value: boxValue(\.size, fallback: box.size), in: 6...72) { Text("\(Int(box.size)) pt") }
                        .accessibilityLabel("Font size")
                    Picker("Color", selection: boxValue(\.ink, fallback: box.ink)) {
                        ForEach(PageMarkup.InkColor.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    widthSlider
                case .signature:
                    widthSlider
                case .note:
                    Button("Edit Note", action: editNote)
                case .redaction:
                    EmptyView()
                }
                if let placement = session.preview?.layout.placement(for: mark), !placement.canDraw, placement.textFits {
                    Button("Move to Center") { session.moveToCenter(mark) }
                }
            }
        }
        .padding(12)
        .frame(width: 204)
    }

    private var widthSlider: some View {
        Slider(value: Binding(get: { session.mark(mark.id)?.width ?? mark.width },
                              set: { value in session.update(mark.id) { $0.width = value } }),
               in: 0.05...0.98) { Text("Width") }
    }

    private func boxValue<T>(_ key: WritableKeyPath<PageMarkup.TextBox, T>, fallback: T) -> Binding<T> {
        Binding(get: {
            if case .text(let box) = session.mark(mark.id)?.content { return box[keyPath: key] }
            return fallback
        }, set: { value in
            session.update(mark.id) {
                guard case .text(var box) = $0.content else { return }
                box[keyPath: key] = value
                $0.content = .text(box)
            }
        })
    }
}
