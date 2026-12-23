import Foundation
import ScanDeskBridge
import XCTest
@testable import ScanDesk

final class LocalMCPTests: XCTestCase {
    @MainActor
    func testSessionsExpireIndependentlyAndDoNotEnterHistory() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = LocalMCP(defaults: defaults)
        let first = MCPClientIdentity(name: "Codex")
        let second = MCPClientIdentity(name: "Claude")
        let start = ContinuousClock.now

        local.updateSession(.init(.heartbeat, client: first), now: start)
        local.updateSession(.init(.heartbeat, client: second), now: start.advanced(by: .seconds(5)))
        XCTAssertEqual(local.clients.map(\.name), ["Claude", "Codex"])
        local.expireClients(now: start.advanced(by: .seconds(16)))
        XCTAssertEqual(local.clients, [second])
        local.updateSession(.init(.disconnect, client: second), now: start.advanced(by: .seconds(17)))
        XCTAssertTrue(local.clients.isEmpty)
        XCTAssertTrue(local.activity.isEmpty)
    }

    @MainActor
    func testAgentStaysConnectedUntilAllPairedSessionsDisconnect() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = LocalMCP(defaults: defaults)
        let token = try XCTUnwrap(local.pair(name: "Codex", scopes: []))
        let grant = try XCTUnwrap(local.grants.first)
        let first = MCPClientIdentity(name: "First session")
        let second = MCPClientIdentity(name: "Second session")

        func send(_ event: MCPSessionUpdate.Event, from client: MCPClientIdentity) {
            let reply = local.dispatch(.session(.init(event, client: client, pairingToken: token))) { _ in
                XCTFail("Session updates must not invoke a tool.")
                return .init()
            }
            XCTAssertNil(reply.error)
        }

        send(.heartbeat, from: first)
        send(.heartbeat, from: second)
        XCTAssertEqual(local.clients.map(\.name), ["Codex"])
        send(.disconnect, from: first)
        XCTAssertEqual(local.clients.map(\.name), ["Codex"])
        send(.disconnect, from: second)
        XCTAssertTrue(local.clients.isEmpty)

        send(.heartbeat, from: first)
        send(.heartbeat, from: second)
        local.revoke(grant.id)
        XCTAssertTrue(local.clients.isEmpty)
    }

    @MainActor
    func testStatusPollingKeepsEarlierCallsInHistory() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = LocalMCP(defaults: defaults)
        local.record(.init(command: .startScan), reply: .init(error: "No permission"))
        for _ in 0..<150 { local.record(.init(command: .status), reply: .init()) }
        XCTAssertEqual(local.activity.map(\.command), [.status, .startScan])
        local.record(.init(command: .status), reply: .init(error: "failed"))
        XCTAssertEqual(local.activity.count, 3)
    }

    @MainActor
    func testChangingPermissionsKeepsTheTokenAndPersists() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = LocalMCP(defaults: defaults)
        let token = try XCTUnwrap(local.pair(name: "Codex", scopes: [.text]))
        let id = try XCTUnwrap(local.grants.first?.id)
        func scan(_ mcp: LocalMCP) -> ScanReply {
            var request = ScanRequest(command: .startScan)
            request.pairingToken = token
            return mcp.dispatch(.tool(request)) { _ in ScanReply(message: "started") }
        }
        XCTAssertTrue(try XCTUnwrap(scan(local).error).contains("Codex"))
        local.setScope(.scan, allowed: true, for: id)
        XCTAssertNil(scan(local).error)
        XCTAssertEqual(LocalMCP(defaults: defaults).grants.first?.scopes, [.text, .scan])
        local.setScope(.scan, allowed: false, for: id)
        XCTAssertNotNil(scan(local).error)
    }

    func testMismatchNamesTheCommandOfTheOpenApp() {
        let open = URL(fileURLWithPath: "/Applications/I Still Scan.app/Contents/MacOS/ScanDesk")
        let other = URL(fileURLWithPath: "/tmp/build/I Still Scan.app/Contents/MacOS/scandesk-mcp")
        let own = URL(fileURLWithPath: "/Applications/I Still Scan.app/Contents/MacOS/scandesk-mcp")
        let different = BridgeSocket.mismatchMessage(running: open, helper: other)
        XCTAssertTrue(different.contains("set the command to \(own.path)"))
        XCTAssertTrue(different.contains(other.path))
        XCTAssertTrue(BridgeSocket.mismatchMessage(running: open, helper: own).contains("Quit and reopen"))
    }

    @MainActor
    func testActivityRetainsMetadataAcrossLaunchesAndKeepsTheNewestHundred() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let local = LocalMCP(defaults: defaults)
        for _ in 0..<101 { local.record(.init(command: .pairDuplex), reply: .init()) }

        var export = ScanRequest(command: .exportPDF, filename: "private-name.pdf")
        export.client = MCPClientIdentity(name: "Test\nClient")
        local.record(export, reply: .init(job: ScanJob()))
        local.record(.init(command: .getOCRText), reply: .init(error: "private response"))

        let restored = LocalMCP(defaults: defaults)
        XCTAssertEqual(restored.activity.count, 100)
        XCTAssertEqual(restored.activity[0].command, .getOCRText)
        XCTAssertEqual(restored.activity[0].outcome, .failed)
        XCTAssertEqual(restored.activity[1].clientName, "Test Client")
        XCTAssertEqual(restored.activity[1].outcome, .accepted)
        let saved = try XCTUnwrap(defaults.data(forKey: "localMCPActivity"))
        let contents = String(decoding: saved, as: UTF8.self)
        XCTAssertFalse(contents.contains("private-name.pdf"))
        XCTAssertFalse(contents.contains("private response"))
        XCTAssertTrue(restored.clients.isEmpty)

        restored.clearActivity()
        XCTAssertTrue(LocalMCP(defaults: defaults).activity.isEmpty)
    }

    func testBridgeDecodesSessionEventsAndLegacyToolRequests() throws {
        let client = MCPClientIdentity(name: "Scan Desk Test Host")
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(BridgeRequest.self, from: Data(#"{"command":"status"}"#.utf8))
        guard case .tool(let request) = legacy else { return XCTFail("Expected a tool request.") }
        XCTAssertEqual(request.command, .status)
        XCTAssertNil(request.client)

        let frame = try JSONEncoder().encode(MCPSessionUpdate(.heartbeat, client: client))
        let session = try decoder.decode(BridgeRequest.self, from: frame)
        guard case .session(let update) = session else { return XCTFail("Expected a session update.") }
        XCTAssertEqual(update.sessionEvent, .heartbeat)
        XCTAssertEqual(update.client, client)
    }
}
