import Foundation
import XCTest
@testable import ScanDesk

final class DuplexOrderTests: XCTestCase {
    func testPairsTheLatestTwoPassesAndPreservesEarlierPagesAndLabels() {
        let earlier = page("Earlier")
        let fronts = [page("Scan 1"), page("Scan 2"), page("Scan 3")]
        let backs = [page("Scan 4"), page("Scan 5"), page("Scan 6")]
        let queue = [earlier] + fronts + backs
        let expected = [earlier, fronts[0], backs[2], fronts[1], backs[1], fronts[2], backs[0]]
        var duplex = DuplexOrder()
        duplex.record([earlier], pairable: true)
        duplex.record(fronts, pairable: true)
        duplex.record(backs, pairable: true)

        let paired = duplex.interleave(queue)
        XCTAssertEqual(paired?.map(\.id), expected.map(\.id))
        XCTAssertEqual(paired?.map(\.name), expected.map(\.name))
        XCTAssertTrue(duplex.canUndo)
        XCTAssertEqual(duplex.restore()?.map(\.id), queue.map(\.id))
        XCTAssertNotNil(duplex.pairing(in: queue))
    }

    func testRejectsUnequalPassesEvenWhenTotalPageCountIsEven() {
        let fronts = [page("Front 1"), page("Front 2"), page("Front 3")]
        let backs = [page("Back 3")]
        var duplex = DuplexOrder()
        duplex.record(fronts, pairable: true)
        duplex.record(backs, pairable: true)

        let queue = fronts + backs
        XCTAssertEqual(duplex.pairing(in: queue)?.frontCount, 3)
        XCTAssertEqual(duplex.pairing(in: queue)?.backCount, 1)
        XCTAssertNil(duplex.interleave(queue))
        XCTAssertFalse(duplex.canUndo)
    }

    func testIncompleteAndAutomaticDuplexPassesAreExcluded() {
        let fronts = [page("Front")]
        let second = [page("Incomplete or already paired")]
        var duplex = DuplexOrder()
        duplex.record(fronts, pairable: true)
        duplex.record(second, pairable: false)
        XCTAssertNil(duplex.pairing(in: fronts + second))
    }

    func testPreviouslyPairedSingleSheetDoesNotBecomePartOfTheNextPair() {
        let front = [page("Front")]
        let back = [page("Back")]
        var duplex = DuplexOrder()
        duplex.record(front, pairable: true)
        duplex.record(back, pairable: true)
        XCTAssertNotNil(duplex.interleave(front + back))

        let next = [page("Next front")]
        duplex.record(next, pairable: true)
        XCTAssertNil(duplex.pairing(in: front + back + next))

        let nextBack = [page("Next back")]
        duplex.record(nextBack, pairable: true)
        XCTAssertNotNil(duplex.pairing(in: front + back + next + nextBack))
    }

    func testRejectsAQueueWithPagesMovedBetweenPasses() {
        let fronts = [page("Front 1"), page("Front 2")]
        let backs = [page("Back 2"), page("Back 1")]
        var duplex = DuplexOrder()
        duplex.record(fronts, pairable: true)
        duplex.record(backs, pairable: true)
        XCTAssertNil(duplex.pairing(in: [fronts[0], backs[0], fronts[1], backs[1]]))
    }

    private func page(_ name: String) -> DocumentPage {
        DocumentPage(file: URL(fileURLWithPath: "/unused.tiff"), name: name, content: .image(0), scannerDPI: 300)
    }
}
