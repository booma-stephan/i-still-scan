import SwiftUI

struct DocumentInfo: View {
    let pages: [DocumentPage]
    let selectedCount: Int
    let exportedBytes: Int64?
    let status: String
    let scanner: String?

    @State private var measurement: (files: Set<URL>, bytes: Int64?)?

    var body: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
            Text("Document Info")
                .font(ScanDeskStyle.heading)
                .accessibilityAddTraits(.isHeader)
            Text(status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            Form {
                LabeledContent("Pages", value: pages.count.formatted())
                LabeledContent("Selected", value: selectedCount.formatted())
                LabeledContent("Source Size", value: sourceSize)
                    .help("Total size of the original files used by the current pages")
                if let exportedBytes {
                    LabeledContent("Exported PDF", value: Self.format(exportedBytes))
                }
                if let scanner {
                    LabeledContent("Scanner", value: scanner)
                }
            }
            .formStyle(.columns)
            .monospacedDigit()
        }
        .padding(ScanDeskStyle.standard)
        .frame(width: 350)
        .task(id: sourceFiles) {
            let files = sourceFiles
            let bytes = await Task.detached(priority: .utility) { Self.sourceByteCount(files) }.value
            guard !Task.isCancelled else { return }
            measurement = (files, bytes)
        }
    }

    private var sourceFiles: Set<URL> { Set(pages.map(\.file)) }

    private var sourceSize: String {
        if pages.isEmpty { return Self.format(0) }
        guard let measurement, measurement.files == sourceFiles else { return "Calculating…" }
        return measurement.bytes.map(Self.format) ?? "Unavailable"
    }

    nonisolated static func sourceByteCount(_ files: Set<URL>) -> Int64? {
        var total: Int64 = 0
        for file in files {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
            total += Int64(size)
        }
        return total
    }

    private static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
