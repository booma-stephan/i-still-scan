import SwiftUI

struct PageEditor: View {
    private enum Automatic: String, Identifiable {
        case crop, deskew
        var id: Self { self }
    }

    let page: DocumentPage
    let apply: (PageAdjustments) -> Void
    let cancel: () -> Void
    @State private var draft: PageAdjustments
    @State private var image: CGImage?
    @State private var shownDraft: PageAdjustments?
    @State private var pending: Automatic?
    @State private var feedback = ""
    @State private var selectionRect: CGRect?
    @State private var previewFailed = false
    @Environment(\.colorScheme) private var colorScheme

    init(page: DocumentPage, apply: @escaping (PageAdjustments) -> Void, cancel: @escaping () -> Void) {
        self.page = page
        self.apply = apply
        self.cancel = cancel
        _draft = State(initialValue: page.adjustments)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: ScanDeskStyle.standard) {
                preview
                Divider()
                ScrollView { controls }
                    .frame(width: 224)
            }
            .padding(ScanDeskStyle.standard)
            Divider()
            HStack {
                Button("Reset to Original") { draft = PageAdjustments(); feedback = "" }
                    .disabled(pending != nil || draft.isOriginal)
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply") { apply(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pending != nil || draft == page.adjustments || shownDraft != draft.uncropped)
            }
            .padding(ScanDeskStyle.standard)
        }
        .frame(width: 760, height: 565)
        .task(id: draft.uncropped) { await refreshPreview() }
        .task(id: pending) {
            if let pending { await analyze(pending) }
        }
    }

    private var preview: some View {
        GeometryReader { proxy in
            ZStack {
                Color(nsColor: ScanDeskStyle.canvas(colorScheme))
                if let image {
                    let aspect = CGFloat(image.width) / CGFloat(image.height)
                    let width = min(max(proxy.size.width - 24, 1), max(proxy.size.height - 24, 1) * aspect)
                    let size = CGSize(width: width, height: width / aspect)
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .overlay {
                            if shownDraft == draft.uncropped {
                                cropOverlay(size: size)
                            }
                        }
                        .frame(width: size.width, height: size.height)
                }
                if shownDraft != draft.uncropped {
                    if previewFailed {
                        Text("Page preview unavailable").padding(8).background(.regularMaterial)
                    } else {
                        ProgressView().controlSize(.small).padding(8).background(.regularMaterial)
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel("Crop preview")
    }

    private func cropOverlay(size: CGSize) -> some View {
        let crop = selectionRect ?? CGRect(x: draft.crop.minX * size.width, y: (1 - draft.crop.maxY) * size.height,
                                           width: draft.crop.width * size.width, height: draft.crop.height * size.height)
        let bounds = CGRect(origin: .zero, size: size)
        let outline = Path { $0.addRect(crop.insetBy(dx: 1, dy: 1)) }
        return ZStack {
            Path { path in
                path.addRect(bounds)
                path.addRect(crop)
            }
            .fill(.black.opacity(0.42), style: FillStyle(eoFill: true))
            outline.stroke(.white, lineWidth: 3)
            outline.stroke(.tint, lineWidth: 1.5)
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 3)
            .onChanged { value in
                guard pending == nil else { return }
                selectionRect = dragRect(from: value.startLocation, to: value.location, in: bounds)
            }
            .onEnded { _ in
                guard let rect = selectionRect else { return }
                selectionRect = nil
                draft.setCrop(CGRect(x: rect.minX / size.width, y: 1 - rect.maxY / size.height,
                                     width: rect.width / size.width, height: rect.height / size.height))
                feedback = ""
            })
    }

    private func dragRect(from start: CGPoint, to end: CGPoint, in bounds: CGRect) -> CGRect {
        CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
               width: abs(start.x - end.x), height: abs(start.y - end.y)).intersection(bounds)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.standard) {
            Text("Edit Page").font(ScanDeskStyle.heading).accessibilityAddTraits(.isHeader)
            Text(page.name).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Button("Rotate Left", systemImage: "rotate.left") { draft.rotate(clockwise: false); feedback = "" }
                Button("Rotate Right", systemImage: "rotate.right") { draft.rotate(clockwise: true); feedback = "" }
            }
            .labelStyle(.iconOnly)
            Divider()
            Text("Straighten").font(.subheadline.weight(.semibold))
            Slider(value: $draft.deskew, in: -12...12, step: 0.1) { Text("Straighten angle") }
            Text("\(draft.deskew, specifier: "%.1f")°")
                .monospacedDigit()
                .accessibilityHidden(true)
            Button("Auto Straighten") { pending = .deskew }
            Divider()
            Text("Crop").font(.subheadline.weight(.semibold))
            Text("Drag to keep an area, or adjust the edges below.")
                .font(.caption).foregroundStyle(.secondary)
            edgeSlider("Left", value: draft.crop.minX, maximum: draft.crop.maxX - 0.025) { value in
                draft.setCrop(CGRect(x: value, y: draft.crop.minY,
                                     width: draft.crop.maxX - value, height: draft.crop.height))
            }
            edgeSlider("Right", value: 1 - draft.crop.maxX, maximum: 0.975 - draft.crop.minX) { value in
                draft.setCrop(CGRect(x: draft.crop.minX, y: draft.crop.minY,
                                     width: 1 - value - draft.crop.minX, height: draft.crop.height))
            }
            edgeSlider("Top", value: 1 - draft.crop.maxY, maximum: 0.975 - draft.crop.minY) { value in
                draft.setCrop(CGRect(x: draft.crop.minX, y: draft.crop.minY,
                                     width: draft.crop.width, height: 1 - value - draft.crop.minY))
            }
            edgeSlider("Bottom", value: draft.crop.minY, maximum: draft.crop.maxY - 0.025) { value in
                draft.setCrop(CGRect(x: draft.crop.minX, y: value,
                                     width: draft.crop.width, height: draft.crop.maxY - value))
            }
            HStack {
                Button("Auto Crop") { pending = .crop }
                Button("Reset Crop") { draft = draft.uncropped; feedback = "" }.disabled(!draft.isCropped)
            }
            if pending != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Analyzing page")
            } else if !feedback.isEmpty {
                Text(feedback).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .disabled(pending != nil)
    }

    private func edgeSlider(_ label: String, value: Double, maximum: Double,
                            set: @escaping (Double) -> Void) -> some View {
        Slider(value: Binding(get: { value }, set: set), in: 0...max(maximum, 0.001)) {
            Text(label).frame(width: 44, alignment: .leading)
        }
        .controlSize(.small)
    }

    private func refreshPreview() async {
        let edits = draft.uncropped
        previewFailed = false
        do { try await Task.sleep(for: .milliseconds(65)) }
        catch { return }
        let rendered = await page.adjusted(edits).renderPreview(maxPixels: 1_300, priority: .userInitiated)
        guard !Task.isCancelled else { return }
        image = rendered
        shownDraft = rendered == nil ? nil : edits
        previewFailed = rendered == nil
    }

    private func analyze(_ operation: Automatic) async {
        var edits = draft.uncropped
        if operation == .deskew { edits.deskew = 0 }
        let input = page.adjusted(edits)
        let worker = Task.detached(priority: .userInitiated) {
            switch operation {
            case .crop: try PageAnalysis.crop(for: input).map(AutomaticResult.crop)
            case .deskew: try PageAnalysis.deskew(for: input).map(AutomaticResult.deskew)
            }
        }
        do {
            let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            switch result {
            case .crop(let rect): draft.setCrop(rect); feedback = ""
            case .deskew(let angle): draft.deskew = (angle * 10).rounded() / 10; feedback = ""
            case nil: feedback = operation == .crop ? "No page edge detected. Drag to crop." : "No reliable tilt detected. Use the angle slider."
            }
        } catch {
            if !Task.isCancelled { feedback = "Could not analyze this page. You can adjust it manually." }
        }
        pending = nil
    }

    private enum AutomaticResult: Sendable { case crop(CGRect), deskew(Double) }
}
