import Dispatch
import Logging
import Testing
@testable import MinimalDNS

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private func udpSocket() throws -> Int32 {
#if os(Linux)
    let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
#else
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
#endif
    try #require(fd >= 0)
    return fd
}

private func withAddress<T>(_ address: inout sockaddr_in,
                            _ body: (UnsafeMutablePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafeMutablePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
}

@Suite
struct UDPTransportTests {
    private func bindLoopback(_ server: Int32, port: UInt16 = 0) throws -> UInt16 {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.bigEndian
        let bound = withAddress(&address) { bind(server, $0, $1) }
        try #require(bound == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withAddress(&address) { ptr, _ in getsockname(server, ptr, &length) }
        try #require(status == 0)

        return UInt16(bigEndian: address.sin_port)
    }

    private func receiveQuery(_ server: Int32, from client: inout sockaddr_in) async throws -> [UInt8] {
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var packet = [UInt8](repeating: 0, count: 512)
        let deadline = ContinuousClock.now + .seconds(2)
        var count = -1
        repeat {
            count = withAddress(&client) { ptr, _ in
                recvfrom(server, &packet, 512, Int32(MSG_DONTWAIT), ptr, &length)
            }
            if count >= 0 { break }
            try #require(errno == EAGAIN || errno == EWOULDBLOCK)
            try await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < deadline
        try #require(count >= 12)
        return Array(packet.prefix(count))
    }

    @Test
    func hostnameInitialization() async throws {
        _ = try await MinimalDNS(servers: ["localhost"], logger: Logger(label: "UDPTransportTests"))
    }

    @Test
    func cancelledSocketSetupClosesDescriptor() async throws {
        let fd = try udpSocket()
        let port = try bindLoopback(fd)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let finish = DispatchSemaphore(value: 0)
        let setup = Task {
            try await Resolver.openSocketAsync {
                signal.yield(())
                // Only the blocking setup queue waits here.
                finish.wait()
                return .init(rawValue: fd)
            }
        }
        for await _ in started { break }
        setup.cancel()
        finish.signal()
        await #expect(throws: CancellationError.self) { try await setup.value }

        let probe = try udpSocket()
        defer { close(probe) }
        let rebound = try bindLoopback(probe, port: port)
        #expect(rebound == port)
    }

    @Test
    func setupFailureReachesCaller() async throws {
        let invalid = "invalid::address::"
        do {
            _ = try await MinimalDNS(servers: [invalid], logger: Logger(label: "UDPTransportTests"))
            Issue.record("Expected invalid server to fail during initialization")
        } catch Resolver.Error.unableToFindServer(let server) {
            #expect(server == invalid)
        }
    }

    private func sendReply(_ packet: [UInt8], from server: Int32, to client: sockaddr_in) throws {
        var address = client
        let sent = withAddress(&address) { sendto(server, packet, packet.count, 0, $0, $1) }
        try #require(sent == packet.count)
    }

    @Test
    func invalidRepliesLeaveFirstRequestPending() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let resolver = try await Resolver(server: "127.0.0.1", port: bindLoopback(server),
                                          logger: Logger(label: "UDPTransportTests"))
        let request = DNSRequest(name: ["example", "test"], questions: [.init(recordType: .a)])
        var client = sockaddr_in()
        async let result = resolver.resolve(request, timeout: 2)
        var query = try await receiveQuery(server, from: &client)

        // A truncated question previously produced a synthetic FORMERR for ID zero.
        let malformed: [UInt8] = [0x12, 0x34, 0x80, 0, 0, 1, 0, 0, 0, 0, 0, 0]
        #expect(DNSResponse(packet: malformed) == nil)
        try sendReply(malformed, from: server, to: client)
        try sendReply(query, from: server, to: client) // QR clear
        query[2] |= 0x80
        var wrongName = query
        wrongName[13] = 120 // xxample.test
        try sendReply(wrongName, from: server, to: client)
        var wrongType = makeUDPRequestPacketContents(transactionId: 0, flags: [.response],
                                                      name: request.name, questions: [.init(recordType: .aaaa)])
        wrongType[3] = 3 // NXDOMAIN must match the question too.
        try sendReply(wrongType, from: server, to: client)

        // A valid mixed-case reply with a genuine FORMERR must still be delivered.
        query[13] = 69 // Example.test
        query[3] = 1
        try sendReply(query, from: server, to: client)
        guard case .result(let reply) = try await result,
              reply.flags.contains(.response), case .formatError = reply.code else {
            Issue.record("Expected only the matching server error to complete the request")
            return
        }
    }

    @Test
    func echoedQuestionsMustMatchExactlyOnce() throws {
        let a = DNSQuestion(recordType: .a)
        let aaaa = DNSQuestion(recordType: .aaaa)
        let request = DNSRequest(name: ["example"], questions: [a, aaaa])
        func matches(_ questions: [DNSQuestion]) throws -> Bool {
            let packet = makeUDPRequestPacketContents(transactionId: 1, flags: [.response],
                                                       name: request.name, questions: questions)
            return try #require(DNSReply(packet: packet)).matches(request)
        }
        #expect(try matches([aaaa, a]))
        #expect(try !matches([a, a]))
        #expect(try !matches([a]))
        #expect(try !matches([]))
    }

    @Test
    func cancellationIsIndependentAndSkipsRetries() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let dns = try await MinimalDNS(servers: ["127.0.0.1"], port: bindLoopback(server),
                                       logger: Logger(label: "UDPTransportTests"))
        var client = sockaddr_in()
        let first = Task { try await dns.lookup(name: "example.test") }
        var late = try await receiveQuery(server, from: &client)
        async let other = dns.lookup(name: "example.test")
        var reply = try await receiveQuery(server, from: &client)
        let start = ContinuousClock.now
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(start.duration(to: .now) < .milliseconds(700))

        late[2] |= 0x80
        late[3] = 3
        try sendReply(late, from: server, to: client)
        reply[2] |= 0x80
        try sendReply(reply, from: server, to: client)
        let results = try await other
        #expect(results.count == 1)
        var byte: UInt8 = 0
        let count = recv(server, &byte, 1, Int32(MSG_DONTWAIT))
        #expect(count == -1 && (errno == EAGAIN || errno == EWOULDBLOCK))
    }

    @Test
    func alreadyCancelledRequestDoesNotSend() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let resolver = try await Resolver(server: "127.0.0.1", port: bindLoopback(server),
                                          logger: Logger(label: "UDPTransportTests"))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await resolver.resolve(DNSRequest(name: ["test"], questions: [.init(recordType: .a)]))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        var byte: UInt8 = 0
        let count = recv(server, &byte, 1, Int32(MSG_DONTWAIT))
        #expect(count == -1 && (errno == EAGAIN || errno == EWOULDBLOCK))
    }

    @Test
    func transactionIDWraparound() {
        var ids = Resolver.TransactionIDs(next: .max)
        #expect(ids.allocate { _ in false } == .max)
        #expect(ids.allocate { $0 == 0 || $0 == 1 } == 2)
        #expect(ids.allocate { _ in true } == nil)
        #expect(ids.allocate { _ in false } == 3)
    }

    @Test(.timeLimit(.minutes(1)))
    func concurrentRepliesAndTimeout() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let resolver = try await Resolver(server: "127.0.0.1", port: bindLoopback(server),
                                    logger: Logger(label: "UDPTransportTests"))
        let request = DNSRequest(name: ["example", "test"], questions: [.init(recordType: .a)])
        var client = sockaddr_in()
        async let first = resolver.resolve(request, timeout: 3)
        var firstPacket = try await receiveQuery(server, from: &client)
        async let dropped = resolver.resolve(request, timeout: 0.1)
        _ = try await receiveQuery(server, from: &client)
        async let last = resolver.resolve(request, timeout: 3)
        var lastPacket = try await receiveQuery(server, from: &client)

        lastPacket[2] |= 0x80
        firstPacket[2] |= 0x80
        firstPacket[3] = 3 // NXDOMAIN
        for packet in [lastPacket, firstPacket] {
            let sent = withAddress(&client) { sendto(server, packet, packet.count, 0, $0, $1) }
            try #require(sent == packet.count)
        }
        guard case .result(let a) = try await first, case .nameError = a.code,
              case .result(let b) = try await last, case .success = b.code,
              case .timeout = try await dropped else {
            Issue.record("Concurrent requests received the wrong replies or timeout")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func idleResolversAllowTimeouts() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let port = try bindLoopback(server)
        var resolvers: [Resolver] = []
        for _ in 0..<64 {
            let resolver = try await Resolver(server: "127.0.0.1", port: port,
                                              logger: Logger(label: "UDPTransportTests"))
            resolvers.append(resolver)
        }
        defer { withExtendedLifetime(resolvers) {} }
        let request = DNSRequest(name: ["example", "test"], questions: [.init(recordType: .a)])
        guard case .timeout = try await resolvers[0].resolve(request, timeout: 0.05) else {
            Issue.record("Expected a timeout with a silent loopback server")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func failedSendThenReplyAndShutdown() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let port = try bindLoopback(server)
        var client = sockaddr_in()
        do {
            let resolver = try await Resolver(server: "127.0.0.1", port: port,
                                        logger: Logger(label: "UDPTransportTests"))
            let questions: Set<DNSQuestion> = [DNSQuestion(recordType: .a)]
            // Force EMSGSIZE without depending on routing or an external server.
            let labels = Array(repeating: String(repeating: "x", count: 63), count: 1024)
            let oversized = DNSRequest(name: labels, questions: questions)
            guard case .result(let failure) = try await resolver.resolve(oversized),
                  case .serverFailure = failure.code else {
                Issue.record("Expected a send failure")
                return
            }

            let request = DNSRequest(name: ["example", "test"], questions: questions)
            async let response = resolver.resolve(request, timeout: 3)
            var packet = try await receiveQuery(server, from: &client)

            // An empty datagram must not shut down the reader.
            let empty = withAddress(&client) { sendto(server, &packet, 0, 0, $0, $1) }
            try #require(empty == 0)
            packet[2] |= 0x80
            let count = packet.count
            let sent = withAddress(&client) { sendto(server, &packet, count, 0, $0, $1) }
            try #require(sent == count)
            guard case .result(let reply) = try await response, case .success = reply.code else {
                Issue.record("Expected a reply after the failed send")
                return
            }
        }

        // The cancellation handler must release the client's port even when idle.
        let probe = try udpSocket()
        defer { close(probe) }
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if withAddress(&client, { bind(probe, $0, $1) }) == 0 { return }
            try #require(errno == EADDRINUSE)
            try await Task.sleep(for: .milliseconds(2))
        } while ContinuousClock.now < deadline
        Issue.record("Resolver socket remained open after teardown")
    }
}
