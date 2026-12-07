import Darwin
import Foundation
import MCP

/// Newline-delimited JSON-RPC with bounded frames and backpressure at the client boundary.
actor BoundedStdio: Transport {
    nonisolated let logger = StdioTransport().logger
    private let channel = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(16))
    private var reader: Task<Void, Never>?

    func connect() throws {
        guard reader == nil else { return }
        let continuation = channel.continuation
        reader = Task.detached {
            do {
                var pending = Data()
                var started: ContinuousClock.Instant?
                var buffer = [UInt8](repeating: 0, count: 8192)
                while !Task.isCancelled {
                    if let started, started.duration(to: .now) > .seconds(10) { throw POSIXError(.ETIMEDOUT) }
                    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&input, 1, 200)
                    if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                    guard ready > 0 else { throw POSIXError(.EIO) }
                    let n = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                    if n == 0 { break }
                    guard n > 0 else { if errno == EINTR { continue }; throw POSIXError(.EIO) }
                    for byte in buffer.prefix(n) {
                        if byte == 10 {
                            if !pending.isEmpty {
                                guard case .enqueued = continuation.yield(Self.initializationCompatibleFrame(pending)) else { throw POSIXError(.ENOBUFS) }
                            }
                            pending = Data()
                            started = nil
                        } else {
                            if pending.isEmpty { started = .now }
                            guard pending.count < 64 * 1024 else { throw POSIXError(.EMSGSIZE) }
                            pending.append(byte)
                        }
                    }
                }
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
    }

    private static func initializationCompatibleFrame(_ data: Data) -> Data {
        guard var request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              request["method"] as? String == "initialize",
              var params = request["params"] as? [String: Any],
              var capabilities = params["capabilities"] as? [String: Any],
              let experimental = capabilities["experimental"] as? [String: Any],
              !(experimental is [String: String]) else { return data }

        // Swift MCP 0.12 decodes experimental capabilities as strings. Codex
        // advertises some as objects, and this server does not use those extensions.
        capabilities["experimental"] = experimental.compactMapValues { $0 as? String }
        params["capabilities"] = capabilities
        request["params"] = params
        return (try? JSONSerialization.data(withJSONObject: request)) ?? data
    }

    func disconnect() {
        reader?.cancel()
        reader = nil
        channel.continuation.finish()
    }

    func send(_ data: Data) throws {
        try FileHandle.standardOutput.write(contentsOf: data + [10])
    }

    func receive() -> AsyncThrowingStream<Data, Error> { channel.stream }
}
