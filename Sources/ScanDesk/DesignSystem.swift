import AppKit
import SwiftUI

enum ScanDeskStyle {
    static let title: Font = .system(size: 29, weight: .semibold, design: .serif)
    static let heading: Font = .headline
    static let metadata: Font = .caption

    static let tight: CGFloat = 6
    static let compact: CGFloat = 10
    static let standard: CGFloat = 16
    static let roomy: CGFloat = 22
    static let thumbnailRadius: CGFloat = 4
    static let toolbarIconWidth: CGFloat = 36
    static let toolbarIconHeight: CGFloat = 30

    static func toolbarImage(_ symbol: String) -> NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 17, weight: .regular))
    }

    static let window = Color(nsColor: .windowBackgroundColor)
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)

    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.63, green: 0.74, blue: 1)
            : Color(red: 0.19, green: 0.35, blue: 0.70)
    }

    static func canvas(_ scheme: ColorScheme) -> NSColor {
        scheme == .dark
            ? NSColor(srgbRed: 0.13, green: 0.15, blue: 0.19, alpha: 1)
            : NSColor(srgbRed: 0.91, green: 0.93, blue: 0.96, alpha: 1)
    }
}

struct ScanDeskActionLabel: View {
    static let importSymbol = "folder"

    let title: LocalizedStringKey
    let symbol: String
    var busyTitle: LocalizedStringKey?

    var body: some View {
        if let busyTitle {
            HStack(spacing: ScanDeskStyle.tight) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(busyTitle)
            }
        } else {
            Label(title, systemImage: symbol)
        }
    }
}

struct WorkspacePaperMark: View {
    let accent: Color

    var body: some View {
        let sheet = RoundedRectangle(cornerRadius: 6)
        ZStack {
            sheet
                .fill(accent.opacity(0.13))
                .strokeBorder(accent.opacity(0.29))
                .frame(width: 44, height: 57)
                .rotationEffect(.degrees(-13))
                .offset(x: -9, y: 1)

            VStack(alignment: .leading, spacing: 5) {
                ForEach([18.0, 26.0, 21.0], id: \.self) { width in
                    Capsule()
                        .fill(accent.opacity(0.37))
                        .frame(width: width, height: 2)
                }
            }
            .frame(width: 45, height: 58)
            .background(ScanDeskStyle.window, in: sheet)
            .overlay { sheet.strokeBorder(accent.opacity(0.47)) }
            .rotationEffect(.degrees(8))
            .offset(x: 8, y: -3)
        }
        .frame(width: 82, height: 78)
        .accessibilityHidden(true)
    }
}

struct WorkspaceImportLabel: View {
    let title: LocalizedStringKey
    let symbol: String
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 14, weight: .medium))
            Spacer(minLength: ScanDeskStyle.tight)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, ScanDeskStyle.standard)
        .frame(minHeight: 44)
        .background(hovering && isEnabled ? Color.primary.opacity(0.06) : .clear)
        .contentShape(Rectangle())
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { hovering = $0 }
    }
}

struct ScanDeskPageTile: View {
    enum State {
        case waiting
        case ready(CGImage)
        case unavailable
    }

    enum Size {
        case compact
        case regular

            var width: CGFloat { self == .compact ? 102 : 146 }
            var height: CGFloat { self == .compact ? 128 : 166 }
            var scale: CGFloat { self == .compact ? 0.7 : 1 }
    }

    let state: State
    var size: Size = .regular

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: ScanDeskStyle.thumbnailRadius)
                .fill(ScanDeskStyle.window)
            switch state {
            case .waiting:
                VStack(alignment: .leading, spacing: 8 * size.scale) {
                    ForEach([58, 84, 76, 49], id: \.self) { width in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.quaternary)
                            .frame(width: CGFloat(width) * size.scale, height: 5 * size.scale)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(26 * size.scale)
            case .ready(let image):
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .scaledToFit()
                    .padding(3)
            case .unavailable:
                Image(systemName: "doc.questionmark")
                    .font(.system(size: size == .compact ? 16 : 22))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            RoundedRectangle(cornerRadius: ScanDeskStyle.thumbnailRadius)
                .strokeBorder(ScanDeskStyle.separator, lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

enum ScanDeskPreviewState: View {
    case empty
    case unavailable

    var body: some View {
        switch self {
        case .empty:
            ContentUnavailableView {
                Label("No pages yet", systemImage: "doc.viewfinder")
            } description: {
                Text("Scan a document or import images and PDFs.")
            }
        case .unavailable:
            ContentUnavailableView("Preview unavailable", systemImage: "doc.questionmark")
        }
    }
}

struct PDFExportBanner: View {
    let progress: PDFExport.Progress
    let preparingShare: Bool
    var cancelling = false
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: ScanDeskStyle.standard) {
            if case let .recognizing(completed, total) = progress {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Indra is adding searchable text")
                        Spacer()
                        Text("\(completed) of \(total) pages")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: Double(completed), total: Double(total))
                        .accessibilityLabel("OCR progress")
                        .accessibilityValue("\(completed) of \(total) pages")
                }
                .font(.callout)
            } else {
                HStack(spacing: ScanDeskStyle.compact) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(status)
                }
                .font(.callout)
                Spacer()
            }
            Button(cancelling ? "Cancelling…" : "Cancel", action: cancel)
                .disabled(cancelling)
        }
        .padding(.horizontal, ScanDeskStyle.standard)
        .padding(.vertical, ScanDeskStyle.compact)
        .background(ScanDeskStyle.panel)
    }

    private var status: LocalizedStringKey {
        switch progress {
        case .preparingPreview: "Preparing PDF preview…"
        case .previewReady, .preparingOCR: "Preparing pages for Indra…"
        case .recognizing: "Adding searchable text…"
        case .compressingPDF: "Compressing PDF…"
        case .savingPDF: preparingShare ? "Preparing PDF to share…" : "Saving PDF…"
        }
    }
}
