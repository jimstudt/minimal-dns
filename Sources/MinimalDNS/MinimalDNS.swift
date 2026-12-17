import Dispatch
import Foundation
import SystemPackage
import Synchronization
import Logging

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public actor MinimalDNS {
    private static let sharedTask = Task {
        var logger = Logger(label: "MinimalDNS")
        logger.logLevel = .notice
        
        return try await MinimalDNS(
            servers: ["1.1.1.1"],
            logger: logger
        )
    }

    public static var shared: MinimalDNS {
        get async throws {
            try await sharedTask.value
        }
    }

    var resolver : Resolver
    let logger : Logger
    let servers : [String]
    var cachedResults : [DNSRequest:([DNSResult],Date)] = [:]
    
    public enum Error : Swift.Error, Equatable {
        case emptyName
        case formatError
        case serverFailure
        case nameError
        case notImplemented
        case refused
        case truncated
        case unknownResponseCode(UInt8)
        case shutdown
        case timeout
        case noServers
    }
    public init(servers: [String] = ["1.1.1.1"], logger: Logger) async throws {
        try await self.init(servers: servers, port: 53, logger: logger)
    }

    init(servers: [String], port: UInt16, logger: Logger) async throws {
        self.logger = logger
        self.servers = servers
        guard let serverName = servers.first else { throw Error.noServers }
        
        self.resolver = try await Resolver(server: serverName, port: port, logger: logger)
    }

    public func lookup(name: String, questions: Set<DNSQuestion> = Set([DNSQuestion(recordType: .a)])) async throws -> [DNSResult] {
        try Task.checkCancellation()
        guard !name.isEmpty else {
            throw Error.emptyName
        }

        let request = DNSRequest(name: try toIdnaLabels(unicode: name), questions: questions)

        if let (servedFromCache, expires) = cachedResults[request] {
            if expires > Date() {
                logger.info("MinimalDNS served \(request) from cache")
                return servedFromCache
            }else {
                cachedResults.removeValue(forKey: request)
            }
        }
        
        let response = try await resolver.query(request)
        try Task.checkCancellation()
        switch response.code {
        case .success(let records):
            if records.allSatisfy(\.records.isEmpty) {
                let authority = response.authorityRecords.map(\.description).joined(separator: "; ")
                let additional = response.additionalRecords.map(\.description).joined(separator: "; ")
                logger.warning(
                    """
                    MinimalDNS got NOERROR with no matching answers for \(request) \
                    authority=[\(authority)] additional=[\(additional)]
                    """
                )
            }
            let minimumTTL = records.map(\.ttl).min() ?? 0

            if minimumTTL > 0 {
                let expires = Date().addingTimeInterval(TimeInterval(minimumTTL))
                cachedResults[request] = (records, expires)
                logger.info("MinimalDNS caching \(name) for \(Int(minimumTTL))s")
            } else {
                logger.info("MinimalDNS not caching \(name) as TTL is 0")
            }
            return records
        case .formatError:
            throw Error.formatError
        case .serverFailure:
            throw Error.serverFailure
        case .nameError:
            throw Error.nameError
        case .notImplemented:
            throw Error.notImplemented
        case .refused:
            throw Error.refused
        case .unknown(let code):
            throw Error.unknownResponseCode(code)
        }
    }

    public func lookupIPv4( name: String ) async throws -> [IPAddress] {
        let results = try await lookup(name: name, questions: Set([DNSQuestion(recordType: .a)]))
        return results
            .flatMap(\.records)
            .compactMap { record in
                guard case .a(let address) = record.value else {
                    return nil
                }
                return address
            }
    }

    public func lookupIPv6( name: String ) async throws -> [IPAddress] {
        let results = try await lookup(name: name, questions: Set([DNSQuestion(recordType: .aaaa)]))
        return results
            .flatMap(\.records)
            .compactMap { record in
                guard case .aaaa(let address) = record.value else {
                    return nil
                }
                return address
            }
    }

    public func lookupNS( name: String ) async throws -> [String] {
        let results = try await lookup(name: name, questions: Set([DNSQuestion(recordType: .ns)]))
        return results
            .flatMap(\.records)
            .compactMap { record in
                guard case .ns(let host) = record.value else {
                    return nil
                }
                return host
            }
    }

    public func lookupTXT( name: String ) async throws -> [String] {
        let results = try await lookup(name: name, questions: Set([DNSQuestion(recordType: .txt)]))
        return results
            .flatMap(\.records)
            .compactMap { record -> String? in
                guard case .txt(let values) = record.value else {
                    return nil
                }
                return values.joined()
            }
    }

    public func lookupPTR( name: String ) async throws -> [String] {
        let results = try await lookup(name: name, questions: Set([DNSQuestion(recordType: .ptr)]))
        return results
            .flatMap(\.records)
            .compactMap { record in
                guard case .ptr(let host) = record.value else {
                    return nil
                }
                return host
            }
    }
    
}


public actor Resolver {
    // The actor owns completion. The I/O queue only needs to know whether to skip a send.
    private final class RequestToken: Sendable {
        let cancelled = Atomic<Bool>(false)
    }

    private struct PendingRequest {
        let request: DNSRequest
        let token: RequestToken
        let deadline: ContinuousClock.Instant
        let continuation: CheckedContinuation<Response, any Swift.Error>
    }

    private let logger: Logger
    private let socket: FileDescriptor
    private let io = DispatchQueue(label: "MinimalDNS.UDP")
    private let reader: DispatchSourceRead
    private var pending: [UInt16: PendingRequest] = [:]
    private var transactionIDs = TransactionIDs()
    private var reaper: Task<Void, Never>?
    private var wakeup: ContinuousClock.Instant?

    enum Error : Swift.Error {
        case unableToFindServer(String)
        case socketOpenFailed(Errno)
        case socketConnectFailed(Errno)
        case socketConfigurationFailed(Errno)
    }
    
    public enum Response : Sendable {
        case result(DNSResponse)
        case timeout
        case shutdown
    }
    
    public init(server: String = "1.1.1.1", logger: Logger) async throws {
        try await self.init(server: server, port: 53, logger: logger)
    }

    init(server: String, port: UInt16, logger: Logger) async throws {
        self.logger = logger
        let socket = try await Self.openSocketAsync {
            try Self.openSocket(server: server, port: port)
        }
        self.socket = socket
        let reader = DispatchSource.makeReadSource(fileDescriptor: socket.rawValue, queue: io)
        self.reader = reader
        let receive: @Sendable (DNSReply) -> Void = { [weak self] reply in
            Task { await self?.receive(reply) }
        }
        reader.setEventHandler {
            Self.readAvailable(socket: socket, logger: logger, receive: receive)
        }
        reader.setCancelHandler { try? socket.close() }
        reader.activate()
    }

    isolated deinit {
        // The cancellation handler runs on the serial I/O queue after queued sends.
        reader.cancel()
        reaper?.cancel()
        for id in pending.keys {
            finish(id, with: .success(.shutdown))
        }
    }

    struct TransactionIDs {
        var next: UInt16 = 0

        mutating func allocate(isPending: (UInt16) -> Bool) -> UInt16? {
            let start = next
            repeat {
                let id = next
                next &+= 1
                if !isPending(id) { return id }
            } while next != start
            return nil
        }
    }

    private var activeTCP = 0

    func query(_ request: DNSRequest) async throws -> DNSResponse {
        let attempts: [(size: UInt16, timeout: Float)] = [(4096, 0.750), (1232, 1.5)]
        for attempt in attempts {
            switch try await resolveUDP(request, timeout: attempt.timeout, size: attempt.size) {
            case .result(let response):
                if !response.flags.contains(.truncated) { return response }
                logger.debug("Truncated UDP reply for \(request), retrying over TCP")
            case .timeout:
                continue
            case .shutdown:
                throw MinimalDNS.Error.shutdown
            }
            break
        }

        // Bound descriptor use even if a burst of queries all need fallback.
        try Task.checkCancellation()
        guard activeTCP < 16 else { throw MinimalDNS.Error.serverFailure }
        activeTCP += 1
        defer { activeTCP -= 1 }
        let exchange = try TCPExchange(udp: socket.rawValue)
        return try await exchange.query(request)
    }

    /// Throws CancellationError if cancelled while waiting for the server.
    public func resolve(_ request: DNSRequest, timeout: Float = 0.750) async throws -> Response {
        try await resolveUDP(request, timeout: timeout, size: 1232)
    }

    private func resolveUDP(_ request: DNSRequest, timeout: Float, size: UInt16) async throws -> Response {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout > 0 else { return .timeout }
        guard let id = transactionIDs.allocate(isPending: { pending[$0] != nil }) else {
            return .timeout
        }

        let deadline = ContinuousClock.now + .seconds(min(Double(timeout), Double(Int32.max)))
        let packet = makeUDPRequestPacketContents(
            transactionId: id,
            flags: [.recursionDesired],
            name: request.name,
            questions: request.questions.sorted(),
            udpSize: size
        )
        logger.debug("resolver sending DNS query: \(request)")
#if PACKET_LOGGING
        logger.debug("resolver request packet \(Self.hexDump(packet))")
#endif
        // Both the reader and the timer refer back to the resolver weakly.
        defer { withExtendedLifetime(self) {} }
        let token = RequestToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = PendingRequest(request: request, token: token, deadline: deadline,
                                             continuation: continuation)
                scheduleReaper(at: deadline)
                io.async { [weak self, socket, logger] in
                    guard !token.cancelled.load(ordering: .relaxed), ContinuousClock.now < deadline else { return }
                    if let error = Self.sendPacket(packet, socket: socket) {
                        logger.error("resolver socket write failed: \(error)")
                        let failure = DNSResponse(transactionID: id, rawFlags: 0, flags: [], code: .serverFailure)
                        Task { await self?.finish(id, token: token, with: .success(.result(failure))) }
                    }
                }
            }
        } onCancel: { [weak self] in
            token.cancelled.store(true, ordering: .relaxed)
            Task { await self?.finish(id, token: token, with: .failure(CancellationError())) }
        }
    }

    private func receive(_ reply: DNSReply) {
        let id = reply.response.transactionID
        guard let entry = pending[id], reply.matches(entry.request) else { return }
        finish(id, with: .success(.result(reply.response)))
    }

    private func finish(_ id: UInt16, token: RequestToken? = nil, with result: Result<Response, any Swift.Error>) {
        // A cancellation or send failure can arrive after the wire ID has been reused.
        if let token, pending[id]?.token !== token { return }
        guard let request = pending.removeValue(forKey: id) else { return }
        request.continuation.resume(with: result)
        // An early wakeup is cheaper than rescanning pending on every reply.
        if pending.isEmpty {
            reaper?.cancel()
            reaper = nil
            wakeup = nil
        }
    }

    private func scheduleReaper(at deadline: ContinuousClock.Instant) {
        if let wakeup, wakeup <= deadline { return }
        reaper?.cancel()
        wakeup = deadline
        reaper = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
            } catch { return }
            await self?.reapTimedOutRequests()
        }
    }

    private func reapTimedOutRequests() {
        guard !Task.isCancelled else { return }
        reaper = nil
        wakeup = nil
        let now = ContinuousClock.now
        let expired = pending.compactMap { id, request in request.deadline <= now ? id : nil }
        for id in expired {
            finish(id, with: .success(.timeout))
        }
        if let next = pending.values.lazy.map(\.deadline).min() {
            scheduleReaper(at: next)
        }
    }

    // A slow system lookup must not stall packet I/O or unrelated initializers.
    private static let setupQueue = DispatchQueue(label: "MinimalDNS.setup", attributes: .concurrent)

    static func openSocketAsync(_ open: @escaping @Sendable () throws -> FileDescriptor) async throws -> FileDescriptor {
        try Task.checkCancellation()
        let socket = try await withCheckedThrowingContinuation { continuation in
            setupQueue.async {
                continuation.resume(with: Result { try open() })
            }
        }
        // getaddrinfo cannot be interrupted. Until the read source takes ownership,
        // cancellation leaves us responsible for closing the newly opened socket.
        if Task.isCancelled {
            try? socket.close()
            throw CancellationError()
        }
        return socket
    }

    private static func openSocket(server: String, port: UInt16) throws -> FileDescriptor {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC

	#if os(Linux)
	    hints.ai_socktype = Int32(SOCK_DGRAM.rawValue)
	    hints.ai_protocol = Int32(IPPROTO_UDP)
	#else
	    hints.ai_socktype = SOCK_DGRAM
	    hints.ai_protocol = IPPROTO_UDP
        #endif

        var infoPointer: UnsafeMutablePointer<addrinfo>?
        let lookupStatus = server.withCString { serverName in
            String(port).withCString { port in
                getaddrinfo(serverName, port, &hints, &infoPointer)
            }
        }
	
        guard lookupStatus == 0, let firstInfo = infoPointer else {
            throw Error.unableToFindServer(server)
        }
        defer {
            freeaddrinfo(firstInfo)
        }

        var currentInfo: UnsafeMutablePointer<addrinfo>? = firstInfo
        var lastSocketError: Errno = .noSuchFileOrDirectory
        var lastConnectError: Errno = .noSuchFileOrDirectory

        while let info = currentInfo?.pointee {
            let rawSocket = Self.makeSocket(
                family: info.ai_family,
                type: info.ai_socktype,
                protocol: info.ai_protocol
            )
            guard rawSocket >= 0 else {
                lastSocketError = Errno(rawValue: errno)
                currentInfo = info.ai_next
                continue
            }

            let fileDescriptor = FileDescriptor(rawValue: rawSocket)
            if connect(fileDescriptor.rawValue, info.ai_addr, info.ai_addrlen) == 0 {
                let flags = fcntl(rawSocket, F_GETFL)
                guard flags >= 0, fcntl(rawSocket, F_SETFL, flags | O_NONBLOCK) == 0 else {
                    let error = Errno(rawValue: errno)
                    try? fileDescriptor.close()
                    throw Error.socketConfigurationFailed(error)
                }
                return fileDescriptor
            }

            lastConnectError = Errno(rawValue: errno)
            try? fileDescriptor.close()
            currentInfo = info.ai_next
        }

        if lastConnectError != .noSuchFileOrDirectory {
            throw Error.socketConnectFailed(lastConnectError)
        }
        throw Error.socketOpenFailed(lastSocketError)
    }

    private static func makeSocket(family: Int32, type: Int32, protocol: Int32) -> Int32 {
#if canImport(Darwin)
        Darwin.socket(family, type, `protocol`)
#elseif canImport(Glibc)
        Glibc.socket(family, type, `protocol`)
#else
        -1
#endif
    }

    private static func readAvailable(socket: FileDescriptor, logger: Logger, receive: (DNSReply) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 4096)

        // Bound each turn so a continuous stream of replies cannot starve writes or shutdown.
        for _ in 0..<64 {
            let count = buffer.withUnsafeMutableBytes { bytes in
                recv(socket.rawValue, bytes.baseAddress, bytes.count, 0)
            }
            if count < 0 {
                let error = errno
                if error == EINTR { continue }
                if error == EAGAIN || error == EWOULDBLOCK { return }
                // A connected UDP socket can report an error for a previous datagram.
                logger.error("resolver socket read failed: \(Self.errorDescription(errno: error))")
                return
            }

            // Empty UDP datagrams are not EOF. A DNS header needs at least 12 bytes.
            guard count >= 12 else { continue }
            let packet = Array(buffer.prefix(count))
            guard let reply = DNSReply(packet: packet) else { continue }
#if PACKET_LOGGING
            logger.debug("resolver received \(count) bytes")
            logger.debug("resolver packet \(Self.hexDump(packet))")
            logger.debug("resolver response \(reply.response)")
#endif
            receive(reply)
        }
    }

    private static func sendPacket(_ packet: [UInt8], socket: FileDescriptor) -> Errno? {
        packet.withUnsafeBytes { bytes in
            while send(socket.rawValue, bytes.baseAddress, bytes.count, 0) < 0 {
                let error = errno
                if error != EINTR { return Errno(rawValue: error) }
            }
            return nil
        }
    }

    private static func errorDescription(errno: Int32) -> String {
#if canImport(Darwin)
        String(cString: Darwin.strerror(errno))
#elseif canImport(Glibc)
        String(cString: Glibc.strerror(errno))
#else
        "errno \(errno)"
#endif
    }

    private static func hexDump(_ packet: [UInt8]) -> String {
        packet.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
