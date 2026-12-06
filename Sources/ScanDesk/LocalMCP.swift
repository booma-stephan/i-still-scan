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
    let outcome: Outcome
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

    private static let activityKey = "localMCPActivity"
    static let historyLimit = 100
    private static let sessionTimeout: Duration = .seconds(15)
    private let defaults: UserDefaults
    private var source: DispatchSourceRead?
    private var lock: Int32 = -1
    private var socketPath: String?
    private var generation = UUID()
    private var activeConnections = 0
    private var sessions: [UUID: (client: MCPClientIdentity, lastContact: ContinuousClock.Instant)] = [:]
    private var expirationTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
            self.error = "Could not enable Local MCP. \(error.localizedDescription)"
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
        defaults.removeObject(forKey: Self.activityKey)
    }

    func updateSession(_ update: MCPSessionUpdate, now: ContinuousClock.Instant = .now) {
        switch update.sessionEvent {
        case .heartbeat:
            let client = MCPClientIdentity(id: update.client.id, name: update.client.name)
            sessions[client.id] = (client, now)
        case .disconnect:
            sessions.removeValue(forKey: update.client.id)
        }
        expireClients(now: now)
    }

    func expireClients(now: ContinuousClock.Instant = .now) {
        sessions = sessions.filter { $0.value.lastContact.duration(to: now) < Self.sessionTimeout }
        let connected = sessions.values.map(\.client).sorted {
            if $0.name == $1.name { return $0.id.uuidString < $1.id.uuidString }
            return $0.name < $1.name
        }
        if clients != connected { clients = connected }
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
        activity = [entry] + activity.prefix(Self.historyLimit - 1)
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
                try BridgeSocket.verifyPeer(descriptor)
                let request = try BridgeSocket.read(BridgeRequest.self, from: descriptor)
                let reply = await MainActor.run { [weak self] in
                    guard let self, self.generation == generation else {
                        return ScanReply(error: "Local MCP was disabled in Scan Desk.")
                    }
                    switch request {
                    case .session(let update):
                        self.updateSession(update)
                        return ScanReply()
                    case .tool(let request):
                        let reply = handler(request)
                        self.record(request, reply: reply)
                        return reply
                    }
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
