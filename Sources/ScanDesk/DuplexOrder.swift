import Foundation

struct DuplexOrder {
    struct Pairing {
        let frontCount: Int
        let backCount: Int
        fileprivate let firstIndex: Int
    }

    private struct Pass {
        let pageIDs: [UUID]
        let pairable: Bool
    }

    private var passes: [Pass] = []
    private var nextPassIndex = 0
    private var previousOrder: (pages: [DocumentPage], nextPassIndex: Int)?

    var canUndo: Bool { previousOrder != nil }

    mutating func record(_ pages: [DocumentPage], pairable: Bool) {
        guard !pages.isEmpty else { return }
        invalidateUndo()
        if nextPassIndex > 0 {
            passes.removeFirst(nextPassIndex)
            nextPassIndex = 0
        }
        passes.append(Pass(pageIDs: pages.map(\.id), pairable: pairable))
    }

    func pairing(in pages: [DocumentPage]) -> Pairing? {
        let queueIDs = pages.map(\.id)
        let pair = recentPasses(presentIDs: Set(queueIDs))
        guard pair.count == 2, pair[0].pairable, pair[1].pairable else { return nil }
        let fronts = pair[1].pageIDs
        let backs = pair[0].pageIDs
        let includedCount = fronts.count + backs.count
        guard Array(queueIDs.suffix(includedCount)) == fronts + backs else { return nil }
        return Pairing(frontCount: fronts.count, backCount: backs.count, firstIndex: pages.count - includedCount)
    }

    func pendingPageIDs(in pages: [DocumentPage]) -> Set<UUID> {
        let queueIDs = pages.map(\.id)
        if let pairing = pairing(in: pages) {
            return Set(queueIDs[pairing.firstIndex...])
        }
        guard let last = recentPasses(presentIDs: Set(queueIDs)).first, last.pairable,
              queueIDs.suffix(last.pageIDs.count).elementsEqual(last.pageIDs) else { return [] }
        return Set(last.pageIDs)
    }

    private func recentPasses(presentIDs: Set<UUID>) -> [Pass] {
        Array(passes[nextPassIndex...].reversed().lazy.compactMap { pass -> Pass? in
            let remaining = pass.pageIDs.filter { presentIDs.contains($0) }
            return remaining.isEmpty ? nil : Pass(pageIDs: remaining, pairable: pass.pairable)
        }.prefix(2))
    }

    mutating func abandonPendingPairing(for pageIDs: Set<UUID>) {
        for index in passes.indices.dropFirst(nextPassIndex) {
            let pass = passes[index]
            if pass.pairable, !pageIDs.isDisjoint(with: pass.pageIDs) {
                passes[index] = Pass(pageIDs: pass.pageIDs, pairable: false)
            }
        }
    }

    mutating func interleave(_ pages: [DocumentPage]) -> [DocumentPage]? {
        guard let pairing = pairing(in: pages), pairing.frontCount == pairing.backCount else { return nil }
        let first = pairing.firstIndex
        let split = first + pairing.frontCount
        let fronts = pages[first..<split]
        let backs = pages[split...].reversed()
        let reordered = Array(pages[..<first]) + zip(fronts, backs).flatMap { [$0.0, $0.1] }
        if pairing.frontCount > 1 { previousOrder = (pages, nextPassIndex) }
        nextPassIndex = passes.count
        return reordered
    }

    mutating func restore() -> [DocumentPage]? {
        guard let original = previousOrder else { return nil }
        nextPassIndex = original.nextPassIndex
        invalidateUndo()
        return original.pages
    }

    mutating func invalidateUndo() { previousOrder = nil }
}
