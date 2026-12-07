import ScanDeskBridge
import SwiftUI
import Vision

struct RedactionReview: Identifiable, Codable, Sendable {
    struct Item: Identifiable, Codable, Sendable {
        let page: DocumentPage
        let pageNumber: Int
        let text: String
        let rect: CGRect // Normalized to the current page, measured from the top left.
        let mark: PageMarkup
        var id: UUID { mark.id }
    }

    private(set) var id = UUID()
    let clientName: String
    let items: [Item]
    let unmatched: [RedactionTarget]

    static func locate(_ targets: [RedactionTarget], in pages: [DocumentPage], clientName: String) throws -> Self {
        var items: [Item] = []
        var unmatched: [RedactionTarget] = []
        let byPage = Dictionary(grouping: targets, by: \.page)
        for number in byPage.keys.sorted() {
            try Task.checkCancellation()
            guard pages.indices.contains(number - 1), let targets = byPage[number] else { continue }
            let page = pages[number - 1]
            let bitmap = try page.sanitizedBitmap(maxPixels: 2_500)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            try VNImageRequestHandler(cgImage: bitmap.image).perform([request])
            let terms = Dictionary(targets.map { (normalized($0.text), $0) }, uniquingKeysWith: { first, _ in first })
            var found: Set<String> = []
            let lines = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            for line in lines {
                guard let text = line.topCandidates(1).first?.string else { continue }
                let normalizedLine = normalized(text)
                let matches = terms.keys.filter { normalizedLine.range(of: $0, options: .caseInsensitive) != nil }
                guard !matches.isEmpty else { continue }

                let box = line.boundingBox
                let paddingY = max(box.height * 0.22, 2 / bitmap.size.height)
                let paddingX = paddingY * bitmap.size.height / bitmap.size.width
                let rect = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                    .insetBy(dx: -paddingX, dy: -paddingY)
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard let mark = PageMarkup.redaction(in: rect, basis: page.adjustments) else { continue }
                guard items.count < 150 else { throw SearchError.tooManyMatches }
                items.append(.init(page: page, pageNumber: number, text: text, rect: rect, mark: mark))
                found.formUnion(matches)
            }
            unmatched.append(contentsOf: terms.keys.sorted().filter { !found.contains($0) }.compactMap { terms[$0] })
        }
        return Self(clientName: clientName, items: items, unmatched: unmatched)
    }

    private static func normalized(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private enum SearchError: LocalizedError {
        case tooManyMatches

        var errorDescription: String? { "Too many lines matched. Suggest more specific phrases or fewer pages." }
    }
}

struct RedactionReviewSheet: View {
    let review: RedactionReview
    let apply: (Set<UUID>) -> Void
    let close: () -> Void
    @State private var marked: Set<UUID> = []
    @State private var focused: UUID?
    @State private var showingUnmatched = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.standard) {
            Text("Review Redactions").font(ScanDeskStyle.heading)
                .accessibilityAddTraits(.isHeader)
            Text("\(review.clientName) suggested these areas. Select the lines to redact and check their coverage on the page.")
                .foregroundStyle(.secondary)
            if !review.unmatched.isEmpty {
                Button("Unmatched phrases (\(review.unmatched.count))", systemImage: "exclamationmark.triangle") {
                    showingUnmatched = true
                }
                .popover(isPresented: $showingUnmatched) {
                    VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                        Text("Check these areas manually with Markup → Redact.")
                            .font(.callout)
                        ScrollView {
                            VStack(alignment: .leading, spacing: ScanDeskStyle.compact) {
                                ForEach(review.unmatched, id: \.self) { target in
                                    LabeledContent("Page \(target.page)", value: target.text)
                                }
                            }
                        }
                        .frame(maxHeight: 200)
                    }
                    .padding(ScanDeskStyle.standard)
                    .frame(width: 350)
                }
            }
            HStack(spacing: ScanDeskStyle.standard) {
                List(selection: $focused) {
                    ForEach(review.items) { item in
                        Toggle(isOn: Binding(get: { marked.contains(item.id) }, set: { enabled in
                            focused = item.id
                            if enabled { marked.insert(item.id) } else { marked.remove(item.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Page \(item.pageNumber)").font(.caption).foregroundStyle(.secondary)
                                Text(item.text).lineLimit(2)
                            }
                        }
                        .toggleStyle(.checkbox)
                        .tag(item.id)
                    }
                }
                .frame(width: 232)
                ZStack {
                    Color(nsColor: ScanDeskStyle.canvas(colorScheme))
                    if let item = review.items.first(where: { $0.id == focused }) ?? review.items.first {
                        RedactionReviewPreview(item: item, marked: marked.contains(item.id)).id(item.page.version)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button(marked.count == review.items.count ? "Deselect All" : "Select All") {
                    marked = marked.count == review.items.count ? [] : Set(review.items.map(\.id))
                }
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Add Redactions") { apply(marked) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(marked.isEmpty)
            }
        }
        .padding(ScanDeskStyle.roomy)
        .frame(width: 748, height: 510)
    }
}

private struct RedactionReviewPreview: View {
    let item: RedactionReview.Item
    let marked: Bool
    @State private var image: CGImage?

    var body: some View {
        GeometryReader { proxy in
            if let image {
                let scale = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
                let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                let rect = item.rect
                Image(decorative: image, scale: 1, orientation: .up)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                    .overlay(alignment: .topLeading) {
                        Rectangle()
                            .fill(marked ? .black.opacity(0.70) : .orange.opacity(0.26))
                            .border(.orange, width: 1.5)
                            .frame(width: rect.width * size.width, height: rect.height * size.height)
                            .offset(x: rect.minX * size.width, y: rect.minY * size.height)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Proposed redaction on page \(item.pageNumber)")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(8)
        .task(id: item.page.version) { image = await item.page.renderPreview(maxPixels: 1_600, priority: .userInitiated) }
    }
}
