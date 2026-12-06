import SwiftUI

struct BlankPageReview: Identifiable {
    enum Action {
        case remove
        case pairAndRemove
        case reviewAfterPairing
        case removeWithoutPairing
    }

    struct Item: Identifiable {
        let page: DocumentPage
        let number: Int
        var id: UUID { page.id }
    }

    let id = UUID()
    let items: [Item]
    let skipped: Int
    let pendingDuplexIDs: Set<UUID>
    let canPairDuplex: Bool
    let initiallyMarked: Set<UUID>
}

struct BlankPageReviewSheet: View {
    let review: BlankPageReview
    let apply: (Set<UUID>, BlankPageReview.Action) -> Void
    let close: () -> Void
    @State private var focused: UUID?
    @State private var marked: Set<UUID> = []
    @State private var confirmSkipDuplex = false
    private var affectsDuplex: Bool { !review.pendingDuplexIDs.isDisjoint(with: marked) }
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: ScanDeskStyle.standard) {
            VStack(alignment: .leading, spacing: ScanDeskStyle.tight) {
                Text("Review Likely Blank Pages").font(ScanDeskStyle.heading).accessibilityAddTraits(.isHeader)
                Text("Check the pages you want to remove. Unchecked pages stay in the document.")
                    .foregroundStyle(.secondary)
                if !review.pendingDuplexIDs.isEmpty {
                    Label(
                        review.canPairDuplex
                            ? "Pair the fronts and backs before removing blank pages from these passes."
                            : "Keep one page per side until both duplex passes are ready. You can mark blanks for review after pairing.",
                        systemImage: "rectangle.on.rectangle"
                    )
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if review.skipped > 0 {
                    Text("Could not check \(review.skipped) \(review.skipped == 1 ? "page" : "pages").")
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: ScanDeskStyle.standard) {
                List(selection: $focused) {
                    ForEach(review.items) { item in
                        Toggle(isOn: Binding(
                            get: { marked.contains(item.id) },
                            set: { value in
                                focused = item.id
                                if value { marked.insert(item.id) } else { marked.remove(item.id) }
                            }
                        )) {
                            Text("Page \(item.number)")
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityLabel("Remove page \(item.number)")
                        .tag(item.id)
                    }
                }
                .frame(width: 150)
                ZStack {
                    Color(nsColor: ScanDeskStyle.canvas(colorScheme))
                    if let item = review.items.first(where: { $0.id == focused }) ?? review.items.first {
                        PagePreview(page: item.page).id(item.page.version)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Button(marked.count == review.items.count ? "Deselect All" : "Select All") {
                    marked = marked.count == review.items.count ? [] : Set(review.items.map(\.id))
                }
                Spacer()
                Button("Keep All", action: close).keyboardShortcut(.cancelAction)
                if affectsDuplex {
                    Button("Remove Without Pairing…") { confirmSkipDuplex = true }
                    if review.canPairDuplex {
                        Button("Pair and Remove", role: .destructive) { apply(marked, .pairAndRemove) }
                    } else {
                        Button("Review After Duplex") { apply(marked, .reviewAfterPairing) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    Button(marked.count == 1 ? "Remove 1 Page" : "Remove Pages", role: .destructive) {
                        apply(marked, .remove)
                    }
                    .disabled(marked.isEmpty)
                }
            }
        }
        .padding(ScanDeskStyle.standard)
        .frame(width: 620, height: 495)
        .onAppear {
            focused = review.items.first?.id
            marked = review.initiallyMarked
        }
        .confirmationDialog("Remove pages without duplex pairing?", isPresented: $confirmSkipDuplex,
                            titleVisibility: .visible) {
            Button("Remove Without Pairing", role: .destructive) { apply(marked, .removeWithoutPairing) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The affected scan passes will no longer be eligible for duplex pairing.")
        }
    }
}
