import Darwin
import Foundation

public enum ScanCommand: String, Codable, Sendable {
    case status
    case startScan = "start_scan"
    case cancelScan = "cancel_scan"
    case pairDuplex = "pair_duplex"
    case exportPDF = "export_pdf"
    case getOCRText = "get_ocr_text"
    case suggestPDFName = "suggest_pdf_name"
    case suggestRedactions = "suggest_redactions"
}

public struct RedactionTarget: Codable, Hashable, Sendable {
    public let page: Int
    public let text: String

    public init(page: Int, text: String) {
        self.page = page
        self.text = text
    }
}

public struct ScanRequest: Codable, Sendable {
    public let command: ScanCommand
    public var jobID: UUID?
    public var filename: String?
    public var searchable: Bool?
    public var compression: String?
    public var flattenMarkup: Bool?
    public var page: Int?
    public var offset: Int?
    public var redactionTargets: [RedactionTarget]?
    public var client: MCPClientIdentity?

    public init(command: ScanCommand, jobID: UUID? = nil, filename: String? = nil, searchable: Bool? = nil, compression: String? = nil, flattenMarkup: Bool? = nil, page: Int? = nil, offset: Int? = nil) {
        self.command = command
        self.jobID = jobID
        self.filename = filename
        self.searchable = searchable
        self.compression = compression
        self.flattenMarkup = flattenMarkup
        self.page = page
        self.offset = offset
    }
}

public struct MCPClientIdentity: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        let visibleName = String(String.UnicodeScalarView(name.unicodeScalars.prefix(80)))
            .components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = visibleName.isEmpty ? "Local client" : visibleName
    }
}

public struct MCPSessionUpdate: Codable, Sendable {
    public enum Event: String, Codable, Sendable {
        case heartbeat, disconnect
    }

    public let sessionEvent: Event
    public let client: MCPClientIdentity

    public init(_ event: Event, client: MCPClientIdentity) {
        sessionEvent = event
        self.client = client
    }
}

public enum BridgeRequest: Decodable, Sendable {
    case tool(ScanRequest)
    case session(MCPSessionUpdate)

    private enum CodingKeys: String, CodingKey { case sessionEvent }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.sessionEvent) {
            self = .session(try MCPSessionUpdate(from: decoder))
        } else {
            self = .tool(try ScanRequest(from: decoder))
        }
    }
}

public struct ScanStatus: Codable, Sendable {
    public let scanners: [String]
    public let selectedScanner: String?
    public let scannerStatus: String
    public let scannerBusy: Bool
    public let paperSource: String
    public let requestedDPI: Int
    public let automaticDuplex: Bool
    public let pageCount: Int
    public let canPairDuplex: Bool
    public let importing: Bool
    public let checkingBlankPages: Bool?
    public let blankPagesForReview: Int?
    public let exporting: Bool
    public let exportFolderConfigured: Bool
    public let ocrAvailable: Bool
    public let scanJob: ScanJob?
    public let exportJob: ScanJob?
    public let ocrJob: ScanJob?

    public init(scanners: [String], selectedScanner: String?, scannerStatus: String, scannerBusy: Bool,
                paperSource: String, requestedDPI: Int,
                automaticDuplex: Bool, pageCount: Int, canPairDuplex: Bool, exporting: Bool, importing: Bool = false,
                exportFolderConfigured: Bool, ocrAvailable: Bool, scanJob: ScanJob?, exportJob: ScanJob?, ocrJob: ScanJob? = nil,
                checkingBlankPages: Bool? = nil, blankPagesForReview: Int? = nil) {
        self.scanners = scanners
        self.selectedScanner = selectedScanner
        self.scannerStatus = scannerStatus
        self.scannerBusy = scannerBusy
        self.paperSource = paperSource
        self.requestedDPI = requestedDPI
        self.automaticDuplex = automaticDuplex
        self.pageCount = pageCount
        self.canPairDuplex = canPairDuplex
        self.importing = importing
        self.checkingBlankPages = checkingBlankPages
        self.blankPagesForReview = blankPagesForReview
        self.exporting = exporting
        self.exportFolderConfigured = exportFolderConfigured
        self.ocrAvailable = ocrAvailable
        self.scanJob = scanJob
        self.exportJob = exportJob
        self.ocrJob = ocrJob
    }
}

public struct ScanJob: Codable, Sendable {
    public enum State: String, Codable, Sendable {
        case running, cancelling, completed, cancelled, failed
    }

    public let id: UUID
    public var state: State
    public var message: String?
    public var path: String?

    public init(id: UUID = UUID(), state: State = .running) {
        self.id = id
        self.state = state
    }
}

public struct OCRTextChunk: Codable, Sendable {
    public let jobID: UUID
    public let page: Int
    public let pageCount: Int
    public let offset: Int
    public let text: String
    public let nextOffset: Int?
    public let nextPage: Int?

    public init?(jobID: UUID, pages: [String], page: Int, offset: Int) {
        guard page > 0, page <= pages.count, offset >= 0, offset <= pages[page - 1].unicodeScalars.count else { return nil }
        self.jobID = jobID
        self.page = page
        self.pageCount = pages.count
        self.offset = offset
        let scalars = pages[page - 1].unicodeScalars
        let start = scalars.index(scalars.startIndex, offsetBy: offset)
        let end = scalars.index(start, offsetBy: 4000, limitedBy: scalars.endIndex) ?? scalars.endIndex
        text = String(scalars[start..<end])
        nextOffset = end == scalars.endIndex ? nil : offset + 4000
        nextPage = end == scalars.endIndex && page < pages.count ? page + 1 : nil
    }
}

public struct ScanReply: Codable, Sendable {
    public var status: ScanStatus?
    public var job: ScanJob?
    public var message: String?
    public var error: String?
    public var ocrText: OCRTextChunk?

    public init(status: ScanStatus? = nil, job: ScanJob? = nil, message: String? = nil, error: String? = nil, ocrText: OCRTextChunk? = nil) {
        self.status = status
        self.job = job
        self.message = message
        self.error = error
        self.ocrText = ocrText
    }
}

public enum BridgeSocket {
    private static let maximumMessageBytes = 32_768

    public static func send(_ request: ScanRequest) throws -> ScanReply {
        try exchange(request)
    }

    public static func send(_ update: MCPSessionUpdate) throws -> ScanReply {
        try exchange(update)
    }

    private static func exchange<Message: Encodable>(_ request: Message) throws -> ScanReply {
        let address = try address()
        let descriptor = try makeSocket()
        defer { close(descriptor) }
        let connected = withAddress(address) { address, length in
            connect(descriptor, address, length)
        }
        if connected == -1 {
            if errno == ENOENT || errno == ECONNREFUSED {
                return ScanReply(error: "Open Scan Desk and enable Local MCP in the MCP panel, then retry.")
            }
            throw posixError()
        }
        try verifyPeer(descriptor)
        try write(request, to: descriptor)
        return try read(ScanReply.self, from: descriptor)
    }

    public static func directory() throws -> URL {
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard size > 1 else { throw posixError() }
        var path = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &path, path.count) == size else { throw posixError() }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
            .appendingPathComponent("scandesk-mcp", isDirectory: true)
    }

    public static func path() throws -> String {
        try directory().appendingPathComponent("app.sock").path
    }

    public static func listen() throws -> Int32 {
        let address = try address()
        let descriptor = try makeSocket()
        do {
            try withAddress(address) { address, length in
                guard bind(descriptor, address, length) == 0 else { throw posixError() }
            }
            guard Darwin.listen(descriptor, 8) == 0 else { throw posixError() }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    public static func verifyPeer(_ descriptor: Int32) throws {
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0, user == geteuid() else {
            throw POSIXError(.EACCES)
        }
        try configure(descriptor)
    }

    public static func read<Message: Decodable>(_ type: Message.Type, from descriptor: Int32) throws -> Message {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < maximumMessageBytes {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { throw count == 0 ? POSIXError(.EPIPE) : posixError() }
            let chunk = buffer.prefix(count)
            if let end = chunk.firstIndex(of: 10), data.count + end < maximumMessageBytes {
                data.append(contentsOf: chunk[..<end])
                return try JSONDecoder().decode(type, from: data)
            }
            data.append(contentsOf: chunk)
        }
        throw POSIXError(.EMSGSIZE)
    }

    public static func write<Message: Encodable>(_ message: Message, to descriptor: Int32) throws {
        var data = try JSONEncoder().encode(message)
        guard data.count < maximumMessageBytes else { throw POSIXError(.EMSGSIZE) }
        data.append(10)
        try data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, start.advanced(by: offset), bytes.count - offset)
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { throw count == 0 ? POSIXError(.EPIPE) : posixError() }
                offset += count
            }
        }
    }

    public static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func makeSocket() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw posixError() }
        do {
            try configure(descriptor)
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    private static func configure(_ descriptor: Int32) throws {
        var noSignal: Int32 = 1
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1,
              setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw posixError()
        }
    }

    private static func address() throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = try path().utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { destination in
            bytes.withUnsafeBytes { destination.copyBytes(from: $0) }
        }
        return address
    }

    private static func withAddress<Result>(_ address: sockaddr_un,
                                            _ operation: (UnsafePointer<sockaddr>, socklen_t) throws -> Result) rethrows -> Result {
        var address = address
        return try withUnsafePointer(to: &address) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try operation($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
