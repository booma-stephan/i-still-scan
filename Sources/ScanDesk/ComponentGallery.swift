#if DEBUG
import SwiftUI

struct ComponentGallery: View {
    private enum Section: String, CaseIterable, Identifiable {
        case foundations = "Foundations"
        case actions = "Actions"
        case pages = "Pages"
        case progress = "Export progress"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .foundations: "paintpalette"
            case .actions: "cursorarrow.click"
            case .pages: "doc.on.doc"
            case .progress: "arrow.down.doc"
            }
        }
    }

    private enum Appearance: String, CaseIterable, Identifiable {
        case system = "System"
        case light = "Light"
        case dark = "Dark"

        var id: Self { self }

        var scheme: ColorScheme? {
            switch self {
            case .system: nil
            case .light: .light
            case .dark: .dark
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var section: Section? = .foundations
    @State private var appearance: Appearance = .system
    @State private var lastAction: String?
    @State private var completedPages = 2
    @State private var cancelled = false
    @State private var samplePage: CGImage?

    var body: some View {
        HStack(spacing: 0) {
            List(Section.allCases, selection: $section) { item in
                Label(item.rawValue, systemImage: item.symbol).tag(item)
            }
            .listStyle(.sidebar)
            .frame(width: 174)
            Divider()
            VStack(spacing: 0) {
                HStack {
                    Text((section ?? .foundations).rawValue)
                        .font(ScanDeskStyle.title)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Picker("Appearance", selection: $appearance) {
                        ForEach(Appearance.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                .padding(ScanDeskStyle.roomy)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: ScanDeskStyle.roomy) {
                        switch section ?? .foundations {
                        case .foundations: foundations
                        case .actions: actions
                        case .pages: pages
                        case .progress: progress
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(ScanDeskStyle.roomy)
                }
                .id(section)
            }
            .background(ScanDeskStyle.window)
        }
        .tint(ScanDeskStyle.accent(colorScheme))
        .preferredColorScheme(appearance.scheme)
        .task {
            let renderer = ImageRenderer(content: SampleDocument())
            renderer.scale = 2
            samplePage = renderer.cgImage
        }
    }

    private var foundations: some View {
        Group {
            specimen("Surfaces") {
                HStack(alignment: .top, spacing: ScanDeskStyle.compact) {
                    swatch("Accent", color: ScanDeskStyle.accent(colorScheme))
                    swatch("Preview canvas", color: canvas)
                    swatch("Window", color: ScanDeskStyle.window)
                    swatch("Controls", color: ScanDeskStyle.panel)
                }
            }
            Divider()
            specimen("Typography") {
                Text("I Still Scan").font(ScanDeskStyle.title)
                Text("Scanner").font(ScanDeskStyle.heading)
                Text("Page 2 of 6").font(ScanDeskStyle.metadata.monospacedDigit()).foregroundStyle(.secondary)
            }
            Divider()
            specimen("Spacing") {
                HStack(alignment: .top, spacing: ScanDeskStyle.roomy) {
                    spacingSample(ScanDeskStyle.tight)
                    spacingSample(ScanDeskStyle.compact)
                    spacingSample(ScanDeskStyle.standard)
                    spacingSample(ScanDeskStyle.roomy)
                }
            }
        }
    }

    private var actions: some View {
        Group {
            specimen("Available") {
                HStack(spacing: ScanDeskStyle.standard) {
                    Button {
                        lastAction = "Import Files…"
                    } label: {
                        ScanDeskActionLabel(title: "Import Files…", symbol: ScanDeskActionLabel.importSymbol)
                    }
                    Button {
                        lastAction = "Save PDF…"
                    } label: {
                        ScanDeskActionLabel(title: "Save PDF…", symbol: "arrow.down.doc")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if let lastAction {
                    Text("Pressed \(lastAction)").font(ScanDeskStyle.metadata).foregroundStyle(.secondary)
                }
            }
            Divider()
            specimen("No pages to export") {
                Button {} label: { ScanDeskActionLabel(title: "Save PDF…", symbol: "arrow.down.doc") }
                    .buttonStyle(.borderedProminent)
                    .disabled(true)
            }
            Divider()
            specimen("Working") {
                HStack(spacing: ScanDeskStyle.standard) {
                    Button {} label: {
                        ScanDeskActionLabel(title: "Import Files…", symbol: ScanDeskActionLabel.importSymbol,
                                            busyTitle: "Importing…")
                    }
                    Button {} label: {
                        ScanDeskActionLabel(title: "Save PDF…", symbol: "arrow.down.doc", busyTitle: "Exporting…")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .disabled(true)
            }
        }
    }

    private var pages: some View {
        Group {
            specimen("Thumbnails") {
                HStack(alignment: .top, spacing: ScanDeskStyle.compact) {
                    tile("Waiting for page", state: .waiting)
                    if let samplePage { tile("Page 1", state: .ready(samplePage)) }
                    tile("Page unavailable", state: .unavailable)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, ScanDeskStyle.standard)
                .background(ScanDeskStyle.panel)
            }
            specimen("Preview") {
                ScanDeskPreviewState.empty
                    .frame(maxWidth: .infinity, minHeight: 180)
                    .background(canvas)
                ScanDeskPreviewState.unavailable
                    .frame(maxWidth: .infinity, minHeight: 140)
                    .background(canvas)
            }
        }
    }

    private var progress: some View {
        Group {
            specimen("Searchable PDF") {
                if cancelled {
                    Text("Export cancelled").foregroundStyle(.secondary)
                    Button("Reset Example") {
                        completedPages = 2
                        cancelled = false
                    }
                } else {
                    PDFExportBanner(progress: .recognizing(completed: completedPages, total: 6), preparingShare: false) {
                        cancelled = true
                    }
                    Stepper("Completed pages", value: $completedPages, in: 0...6)
                }
            }
            Divider()
            specimen("Cancelling") {
                PDFExportBanner(progress: .compressingPDF, preparingShare: false, cancelling: true) {}
            }
        }
    }

    private var canvas: Color { Color(nsColor: ScanDeskStyle.canvas(colorScheme)) }

    private func specimen<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
            Text(title).font(ScanDeskStyle.heading).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func swatch(_ title: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.tight) {
            Rectangle().fill(color).frame(height: 52)
                .overlay { Rectangle().strokeBorder(ScanDeskStyle.separator) }
                .accessibilityHidden(true)
            Text(title).font(ScanDeskStyle.metadata)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func spacingSample(_ size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.tight) {
            Rectangle().fill(ScanDeskStyle.accent(colorScheme)).frame(width: size, height: 8)
                .accessibilityHidden(true)
            Text("\(Int(size)) pt").font(ScanDeskStyle.metadata)
        }
    }

    private func tile(_ title: String, state: ScanDeskPageTile.State) -> some View {
        VStack(spacing: ScanDeskStyle.tight) {
            ScanDeskPageTile(state: state, size: .compact)
            Text(title).font(ScanDeskStyle.metadata)
        }
    }
}

private struct SampleDocument: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Delivery note").font(.system(size: 12, weight: .semibold))
            Text("Order 0246").font(.system(size: 7))
            ForEach([84, 69, 76, 52, 73], id: \.self) { width in
                Rectangle().fill(.black.opacity(0.42)).frame(width: CGFloat(width), height: 1)
            }
        }
        .padding(12)
        .frame(width: 108, height: 152, alignment: .topLeading)
        .foregroundStyle(.black)
        .background(.white)
    }
}
#endif
