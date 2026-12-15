import Dispatch
import Foundation
import AsyncAlgorithms
import SystemPackage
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
        
        return try MinimalDNS(
            servers: ["8.8.8.8"],   // No 1.1.1.1 until TCP fall back, they have a problem spuriously returning TC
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
    
    public enum Error : Swift.Error {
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
    public init(servers: [String] = ["8.8.8.8"], logger: Logger) throws { // No 1.1.1.1 until TCP fallback
        self.logger = logger
        self.servers = servers
        guard let serverName = servers.first else { throw Error.noServers }
        
        self.resolver = try .init(server: serverName, logger: logger)
    }

    public func lookup(name: String, questions: Set<DNSQuestion> = Set([DNSQuestion(recordType: .a)])) async throws -> [DNSResult] {
        guard !name.isEmpty else {
            throw Error.emptyName
        }

        let request = DNSRequest(name: try toIdnaLabels(unicode: name), questions: questions)
        _ = request

        if let (servedFromCache, expires) = cachedResults[request] {
            if expires > Date() {
                logger.info("MinimalDNS served \(request) from cache")
                return servedFromCache
            }else {
                cachedResults.removeValue(forKey: request)
            }
        }
        
        let timeouts : [Float] = [ 0.750, 1.5]
        for timeout in timeouts {
            switch await resolver.resolve(request, timeout: timeout) {
            case .result(let response):
                if response.flags.contains(.truncated) {
                    logger.warning("MinimalDNS got truncated response for \(request)")
                    throw Error.truncated
                }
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
            case .timeout:
                continue
            case .shutdown:
                throw Error.shutdown
            }
        }
        throw Error.timeout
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
    typealias QueuedRequest = (
        request: DNSRequest,
        timeoutAt: Date,
        continuation: PendingRequests.CompletionHandler
    )

    let logger : Logger
    let queue = AsyncChannel<QueuedRequest>()
    let serverName : String
    let writer: Task<Void, Never>
    let pending : PendingRequests
    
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
    
    public actor PendingRequests {
        public typealias CompletionHandler = CheckedContinuation<Response, Never>
        typealias PendingRequest = (timeoutAt: Date, continuation: CompletionHandler)
        var pending : [UInt16: PendingRequest] = [:]
        var reaper: Task<Void, Never>? = nil

        var earliestTimeout: Date? {
            pending.values.map(\.timeoutAt).min()
        }

        var timedOutTransactionIDs: [UInt16] {
            let now = Date()
            return pending.compactMap { transactionID, pendingRequest in
                pendingRequest.timeoutAt <= now ? transactionID : nil
            }
        }

        deinit {
            reaper?.cancel()
            for (_, pendingRequest) in pending {
                Task.detached {
                    pendingRequest.continuation.resume( returning: .shutdown )
                }
            }
        }
        
        public func add (_ completion: CompletionHandler, transactionID: UInt16, timeoutAt: Date) {
            if pending[transactionID] != nil {
                fatalError("duplicate transactionID: \(transactionID)")
            }
            pending[transactionID] = (timeoutAt: timeoutAt, continuation: completion)
            if reaper == nil || timeoutAt == earliestTimeout {
                startReaper()
            }
        }
        public func complete(response: DNSResponse) {
            let transactionID = response.transactionID
            let removedWasEarliest = pending[transactionID]?.timeoutAt == earliestTimeout
            if let pendingRequest = pending.removeValue(forKey: transactionID) {
                Task.detached {
                    pendingRequest.continuation.resume(returning: .result(response))
                }
                if removedWasEarliest {
                    startReaper()
                }
            }
        }

        private func startReaper() {
            reaper?.cancel()

            guard let earliestTimeout else {
                reaper = nil
                return
            }

            reaper = Task { [weak self] in
                let delay = max(earliestTimeout.timeIntervalSinceNow, 0)
                let nanoseconds = UInt64(delay * 1_000_000_000)

                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return
                }

                await self?.reapTimedOutRequests()
            }
        }

        private func reapTimedOutRequests() {
            reaper = nil

            for transactionID in timedOutTransactionIDs {
                if let pendingRequest = pending.removeValue(forKey: transactionID) {
                    Task.detached {
                        pendingRequest.continuation.resume(returning: .timeout)
                    }
                }
            }

            startReaper()
        }
    }
    
    public init( server: String = "8.8.8.8", logger: Logger) throws {
        try self.init(server: server, port: 53, logger: logger)
    }

    init(server: String, port: UInt16, logger: Logger) throws {
        self.logger = logger
        self.serverName = server
        let pending = PendingRequests()
        self.pending = pending
        let socket = try Self.openSocket(server: server, port: port)
        self.writer = Self.makeWriter(socket: socket, pending: pending, queue: queue, logger: logger)
    }

    deinit {
        queue.finish()
        writer.cancel()
    }
    
    public func resolve( _ request: DNSRequest, timeout: Float = 0.750) async -> Response {
        // Keep the channel open until the writer has handed off this continuation.
        defer { withExtendedLifetime(self) {} }
        return await withCheckedContinuation { continuation in
            Task {
                let timeoutAt = Date().addingTimeInterval(TimeInterval(timeout))
                await queue.send((request: request, timeoutAt: timeoutAt, continuation: continuation))
            }
        }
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

    private static func readAvailable(socket: FileDescriptor, pending: PendingRequests, logger: Logger) {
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
            let response = DNSResponse(packet: packet)
#if PACKET_LOGGING
            logger.debug("resolver received \(count) bytes")
            logger.debug("resolver packet \(Self.hexDump(packet))")
            logger.debug("resolver response \(response)")
#endif
            Task {
                await pending.complete(response: response)
            }
        }
    }

    private static func sendPacket(_ packet: [UInt8], socket: FileDescriptor, on io: DispatchQueue) async -> Errno? {
        await withCheckedContinuation { continuation in
            io.async {
                let error: Errno? = packet.withUnsafeBytes { bytes in
                    while send(socket.rawValue, bytes.baseAddress, bytes.count, 0) < 0 {
                        let error = errno
                        if error != EINTR { return Errno(rawValue: error) }
                    }
                    return nil
                }
                continuation.resume(returning: error)
            }
        }
    }

    private static func makeWriter(
        socket: FileDescriptor,
        pending: PendingRequests,
        queue: AsyncChannel<QueuedRequest>,
        logger: Logger
    ) -> Task<Void, Never> {
        Task.detached {
            // The writer owns the source and awaits each send. Cancellation cannot
            // close the descriptor until both the last send and read handler finish.
            let io = DispatchQueue(label: "MinimalDNS.UDP")
            let reader = DispatchSource.makeReadSource(fileDescriptor: socket.rawValue, queue: io)
            reader.setEventHandler {
                readAvailable(socket: socket, pending: pending, logger: logger)
            }
            reader.setCancelHandler { try? socket.close() }
            reader.activate()
            defer { reader.cancel() }

            var nextTransactionID: UInt16 = 0

            for await queuedRequest in queue {
                if Task.isCancelled { return }

                let request = queuedRequest.request
                let transactionID = nextTransactionID
                nextTransactionID &+= 1

                await pending.add(
                    queuedRequest.continuation,
                    transactionID: transactionID,
                    timeoutAt: queuedRequest.timeoutAt
                )

                let packet = makeUDPRequestPacketContents(
                    transactionId: transactionID,
                    flags: [.recursionDesired],
                    name: request.name,
                    questions: request.questions.sorted()
                )

                logger.debug("resolver sending DNS query: \(request)")
#if PACKET_LOGGING
                logger.debug("resolver request packet \(Self.hexDump(packet))")
#endif
                
                if let error = await sendPacket(packet, socket: socket, on: io) {
                    logger.error("resolver socket write failed: \(error)")
                    await pending.complete(
                        response: DNSResponse(
                            transactionID: transactionID,
                            rawFlags: 0,
                            flags: [],
                            code: .serverFailure
                        )
                    )
                    continue
                }
#if PACKET_LOGGING
                logger.debug("resolver sent \(packet.count) bytes")
#endif
            }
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
