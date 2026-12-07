import Foundation

struct DuplexOrder: Codable {
    struct Pairing {
        let frontCount: Int
        let backCount: Int
        fileprivate let firstIndex: Int
    }

    private struct Pass: Codable {
        let imported: Bool
        let pageIDs: [UUID]
        let pairable: Bool
    }

    private var passes: [Pass] = []
    private var nextPassIndex = 0
    private enum CodingKeys: CodingKey { case passes, nextPassIndex }
    private var previousOrder: (pages: [DocumentPage], nextPassIndex: Int)?
    var hasValidCursor: Bool { (0...passes.count).contains(nextPassIndex) }
    var includesImports: Bool { passes[nextPassIndex...].suffix(2).contains(where: \.imported) }

    var canUndo: Bool { previousOrder != nil }

    mutating func record(_ pages: [DocumentPage], pairable: Bool, imported: Bool = false) {
        guard !pages.isEmpty else { return }
        invalidateUndo()
        if nextPassIndex > 0 {
            passes.removeFirst(nextPassIndex)
            nextPassIndex = 0
        }
        passes.append(Pass(imported: imported, pageIDs: pages.map(\.id), pairable: pairable))
    }

    func pairing(in pages: [DocumentPage]) -> Pairing? {
        let queueIDs = pages.map(\.id)
        let pair = passes[nextPassIndex...].suffix(2).reversed()
        guard pair.count == 2, pair.allSatisfy(\.pairable) else { return nil }
        let ordered = Array(pair)
        let fronts = ordered[1].pageIDs
        let backs = ordered[0].pageIDs
        let includedCount = fronts.count + backs.count
        guard Array(queueIDs.suffix(includedCount)) == fronts + backs else { return nil }
        return Pairing(frontCount: fronts.count, backCount: backs.count, firstIndex: pages.count - includedCount)
    }

    func pendingPageIDs(in pages: [DocumentPage]) -> Set<UUID> {
        let queueIDs = pages.map(\.id)
        if let pairing = pairing(in: pages) {
            return Set(queueIDs[pairing.firstIndex...])
        }
        guard let last = passes[nextPassIndex...].suffix(2).reversed().first, last.pairable,
              queueIDs.suffix(last.pageIDs.count).elementsEqual(last.pageIDs) else { return [] }
        return Set(last.pageIDs)
    }

    mutating func abandonPendingPairing(for pageIDs: Set<UUID>) {
        for index in passes.indices.dropFirst(nextPassIndex) {
            let pass = passes[index]
            if pass.pairable, !pageIDs.isDisjoint(with: pass.pageIDs) {
                passes[index] = Pass(imported: pass.imported, pageIDs: pass.pageIDs, pairable: false)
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
