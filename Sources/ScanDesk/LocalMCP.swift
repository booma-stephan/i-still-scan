import CryptoKit
import Darwin
import Foundation
import ScanDeskBridge

struct MCPActivity: Codable, Identifiable {
    enum Outcome: String, Codable {
        case completed, accepted, cancelled, failed
    }

    let id: UUID
    let timestamp: Date
    let clientName: String
    let command: ScanCommand
    var outcome: Outcome
}

@MainActor
final class LocalMCP: ObservableObject {
    enum ConnectionState: Equatable {
        case off, waiting, connected(Int), unavailable
    }

    @Published private(set) var listening = false
    @Published private(set) var error: String?
    @Published private(set) var clients: [MCPClientIdentity] = []
    @Published private(set) var activity: [MCPActivity]

    enum Scope: String, Codable, CaseIterable {
        case scan = "Scan and pair pages"
        case text = "Read document text and suggest edits"
        case export = "Save PDF to the export folder"
    }

    struct Grant: Codable, Identifiable {
        let id: UUID
        let name: String
        let digest: Data
        var scopes: Set<Scope>
    }

    @Published private(set) var grants: [Grant]
    private var pendingActivity: [UUID: UUID] = [:]
    private var jobs: [UUID: [UUID]] = [:]
    private var rates: [UUID: (start: ContinuousClock.Instant, calls: Int)] = [:]

    func pair(name: String, scopes: Set<Scope>) -> String? {
        guard grants.count < 16 else { return nil }
        let token = UUID().uuidString + UUID().uuidString
        grants.append(Grant(id: UUID(), name: MCPClientIdentity(name: name).name,
                            digest: Data(SHA256.hash(data: Data(token.utf8))), scopes: scopes))
        saveGrants()
        return token
    }

    /// Applies to the agent's next call. Its token stays the same.
    func setScope(_ scope: Scope, allowed: Bool, for id: UUID) {
        guard let index = grants.firstIndex(where: { $0.id == id }) else { return }
        if allowed { grants[index].scopes.insert(scope) } else { grants[index].scopes.remove(scope) }
        saveGrants()
    }

    func revoke(_ id: UUID) {
        grants.removeAll { $0.id == id }
        jobs[id] = nil
        rates[id] = nil
        sessions = sessions.filter { $0.key.agent != id }
        expireClients()
        saveGrants()
    }

    private func saveGrants() {
        defaults.set(try? JSONEncoder().encode(grants), forKey: "localMCPGrants")
    }

    func dispatch(_ frame: BridgeRequest, handler: (ScanRequest) -> ScanReply) -> ScanReply {
        let token: String?
        switch frame {
        case .tool(let request): token = request.pairingToken
        case .session(let update): token = update.pairingToken
        }
        guard let token, token.utf8.count == 72,
              let grant = grants.first(where: { $0.digest == Data(SHA256.hash(data: Data(token.utf8))) }) else {
            return ScanReply(error: "Pair this agent in I Still Scan → Agents → Setup and set SCAN_DESK_PAIRING_TOKEN.")
        }
        let client = MCPClientIdentity(id: grant.id, name: grant.name)
        switch frame {
        case .session(let update):
            updateSession(.init(update.sessionEvent, client: client), connectionID: update.client.id)
            return ScanReply()
        case .tool(var request):
            request.client = client
            request.pairingToken = nil
            let now = ContinuousClock.now
            var rate = rates[grant.id] ?? (now, 0)
            if rate.start.duration(to: now) >= .seconds(10) { rate = (now, 0) }
            guard rate.calls < 60 else { return ScanReply(error: "Too many tool calls. Retry in ten seconds.") }
            rate.calls += 1
            rates[grant.id] = rate
            let scope: Scope?
            switch request.command {
            case .status: scope = nil
            case .getOCRText, .suggestPDFName, .suggestRedactions: scope = .text
            case .exportPDF: scope = .export
            case .startScan, .cancelScan, .pairDuplex: scope = .scan
            }
            var reply: ScanReply
            var owned = jobs[grant.id] ?? []
            if let scope, !grant.scopes.contains(scope) {
                reply = ScanReply(error: "This tool requires ‘\(scope.rawValue)’. Ask the user to turn it on for “\(grant.name)” in I Still Scan → Agents → Setup, then retry. No new token is needed.")
            } else if let id = request.jobID, !owned.contains(id) {
                reply = ScanReply(error: "This job is unavailable to this client.")
            } else {
                reply = handler(request)
                if let id = reply.job?.id, !owned.contains(id) {
                    owned = Array(owned.suffix(63)) + [id]
                    jobs[grant.id] = owned
                }
                if var status = reply.status {
                    if !owned.contains(where: { $0 == status.scanJob?.id }) { status.scanJob = nil }
                    if !owned.contains(where: { $0 == status.exportJob?.id }) { status.exportJob = nil }
                    if !owned.contains(where: { $0 == status.ocrJob?.id }) { status.ocrJob = nil }
                    reply.status = status
                }
            }
            record(request, reply: reply)
            return reply
        }
    }

    private static let activityKey = "localMCPActivity"
    static let historyLimit = 100
    private static let sessionTimeout: Duration = .seconds(15)
    private let defaults: UserDefaults
    private var source: DispatchSourceRead?
    private var lock: Int32 = -1
    private var socketPath: String?
    private var generation = UUID()
    private var activeConnections = 0
    private struct SessionKey: Hashable {
        let agent: UUID
        let connection: UUID
    }

    private var sessions: [SessionKey: (client: MCPClientIdentity, lastContact: ContinuousClock.Instant)] = [:]
    private var expirationTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        grants = defaults.data(forKey: "localMCPGrants").flatMap { try? JSONDecoder().decode([Grant].self, from: $0) } ?? []
        let saved = defaults.data(forKey: Self.activityKey)
            .flatMap { try? JSONDecoder().decode([MCPActivity].self, from: $0) } ?? []
        activity = Array(saved.prefix(Self.historyLimit))
    }

    var connectionState: ConnectionState {
        if error != nil { return .unavailable }
        guard listening else { return .off }
        return clients.isEmpty ? .waiting : .connected(clients.count)
    }

    func enable(handler: @escaping @MainActor (ScanRequest) -> ScanReply) {
        guard source == nil else { return }
        do {
            try start(handler: handler)
            error = nil
            expirationTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let self else { return }
                    self.expireClients()
                }
            }
        } catch {
            self.error = "Could not enable agent connections. \(error.localizedDescription)"
        }
    }

    func disable() {
        generation = UUID()
        expirationTask?.cancel()
        expirationTask = nil
        sessions.removeAll()
        if !clients.isEmpty { clients = [] }
        source?.cancel()
        source = nil
        if let socketPath { unlink(socketPath) }
        socketPath = nil
        if lock >= 0 { close(lock) }
        lock = -1
        if listening { listening = false }
        if error != nil { error = nil }
    }

    func clearActivity() {
        activity = []
        pendingActivity.removeAll()
        defaults.removeObject(forKey: Self.activityKey)
    }

    func updateSession(_ update: MCPSessionUpdate, connectionID: UUID? = nil, now: ContinuousClock.Instant = .now) {
        let client = update.client
        let key = SessionKey(agent: client.id, connection: connectionID ?? client.id)
        switch update.sessionEvent {
        case .heartbeat:
            sessions[key] = (client, now)
        case .disconnect:
            sessions.removeValue(forKey: key)
        }
        expireClients(now: now)
    }

    func expireClients(now: ContinuousClock.Instant = .now) {
        sessions = sessions.filter { $0.value.lastContact.duration(to: now) < Self.sessionTimeout }
        let connected = Dictionary(sessions.values.map { ($0.client.id, $0.client) },
                                   uniquingKeysWith: { first, _ in first }).values.sorted {
            if $0.name == $1.name { return $0.id.uuidString < $1.id.uuidString }
            return $0.name < $1.name
        }
        if clients != connected { clients = connected }
    }

    func finish(_ job: ScanJob) {
        guard let entry = pendingActivity.removeValue(forKey: job.id),
              let index = activity.firstIndex(where: { $0.id == entry }) else { return }
        switch job.state {
        case .completed: activity[index].outcome = .completed
        case .failed: activity[index].outcome = .failed
        case .cancelled: activity[index].outcome = .cancelled
        case .running, .cancelling: return
        }
        if let saved = try? JSONEncoder().encode(activity) { defaults.set(saved, forKey: Self.activityKey) }
    }

    func record(_ request: ScanRequest, reply: ScanReply) {
        let outcome: MCPActivity.Outcome
        if reply.error != nil || reply.job?.state == .failed {
            outcome = .failed
        } else {
            switch reply.job?.state {
            case .running, .cancelling: outcome = .accepted
            case .cancelled: outcome = .cancelled
            default: outcome = .completed
            }
        }
        let name = MCPClientIdentity(name: request.client?.name ?? "").name
        let entry = MCPActivity(id: UUID(), timestamp: .now, clientName: name,
                                command: request.command, outcome: outcome)
        // Agents poll status about once a second. Keep one entry per run so polling cannot push out real work.
        if request.command == .status, outcome == .completed, let latest = activity.first,
           latest.command == .status, latest.outcome == .completed, latest.clientName == name {
            activity[0] = entry
            if let saved = try? JSONEncoder().encode(activity) { defaults.set(saved, forKey: Self.activityKey) }
            return
        }
        if activity.count >= Self.historyLimit, let oldest = activity.last {
            pendingActivity = pendingActivity.filter { $0.value != oldest.id }
        }
        activity = [entry] + activity.prefix(Self.historyLimit - 1)
        if let job = reply.job, outcome == .accepted, pendingActivity[job.id] == nil { pendingActivity[job.id] = entry.id }
        if let saved = try? JSONEncoder().encode(activity) { defaults.set(saved, forKey: Self.activityKey) }
    }

    private func start(handler: @escaping @MainActor (ScanRequest) -> ScanReply) throws {
        let directory = try BridgeSocket.directory()
        if mkdir(directory.path, 0o700) == -1 && errno != EEXIST { throw BridgeSocket.posixError() }
        var info = stat()
        guard lstat(directory.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        let lockPath = directory.appendingPathComponent("app.lock").path
        let lock = open(lockPath, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard lock >= 0 else { throw BridgeSocket.posixError() }
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw BridgeSocket.posixError() }
            let path = try BridgeSocket.path()
            if unlink(path) == -1 && errno != ENOENT { throw BridgeSocket.posixError() }
            let descriptor = try BridgeSocket.listen()
            guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else {
                let error = BridgeSocket.posixError()
                close(descriptor)
                unlink(path)
                throw error
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
            let generation = self.generation
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.acceptConnection(on: descriptor, generation: generation, handler: handler)
                }
            }
            source.setCancelHandler { close(descriptor) }
            self.source = source
            self.lock = lock
            socketPath = path
            listening = true
            source.resume()
        } catch {
            close(lock)
            throw error
        }
    }

    private func acceptConnection(on listener: Int32, generation: UUID,
                                  handler: @escaping @MainActor (ScanRequest) -> ScanReply) {
        guard generation == self.generation else { return }
        let descriptor = accept(listener, nil, nil)
        guard descriptor >= 0 else { return }
        guard activeConnections < 8, fcntl(descriptor, F_SETFL, 0) != -1 else {
            close(descriptor)
            return
        }
        activeConnections += 1
        Task.detached { [weak self] in
            do {
                try BridgeSocket.verifyPeer(descriptor, sibling: "scandesk-mcp")
                let request = try BridgeSocket.read(BridgeRequest.self, from: descriptor)
                let reply = await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else {
                        return ScanReply(error: "Agent connections were turned off in I Still Scan.")
                    }
                    return self.dispatch(request, handler: handler)
                }
                try BridgeSocket.write(reply, to: descriptor)
            } catch {
                // A disconnected or invalid peer can retry through a new connection.
            }
            close(descriptor)
            await MainActor.run { [weak self] in self?.activeConnections -= 1 }
        }
    }
}
