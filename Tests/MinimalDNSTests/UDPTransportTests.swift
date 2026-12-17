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

extension UDPTransportTests {
    enum FallbackCase: CaseIterable, Sendable {
        case firstTC, secondTC, bothSilent, secondUDP, cancel, stalled, wrongID, tcpTC, earlyEOF, capacity
        case refusedConnect, cancelDuringReadiness
    }

    private func eventually(_ operation: () -> Int32) async throws -> Int32 {
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            let result = operation()
            if result >= 0 { return result }
            try #require(errno == EAGAIN || errno == EWOULDBLOCK)
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func readBytes(_ fd: Int32, count: Int) async throws -> [UInt8] {
        var bytes: [UInt8] = []
        for _ in 0..<count {
            var byte: UInt8 = 0
            let n = try await eventually { Int32(recv(fd, &byte, 1, Int32(MSG_DONTWAIT))) }
            try #require(n == 1)
            bytes.append(byte)
        }
        return bytes
    }

    private func checkCapacity(_ dns: MinimalDNS, udp: Int32, listener: Int32) async throws {
        var tasks: [Task<[DNSResult], any Error>] = []
        var connections: [Int32] = []
        defer {
            for task in tasks { task.cancel() }
            for fd in connections { close(fd) }
        }
        // Hold 16 clients waiting for the first byte of the length prefix.
        // The next lookup must fail promptly, then cancellation must free a slot.
        for index in 0..<18 {
            let task = Task { try await dns.lookup(name: "slot\(index).test") }
            tasks.append(task)
            var client = sockaddr_in()
            var packet = try await receiveQuery(udp, from: &client)
            packet[2] |= 0x82
            try sendReply(packet, from: udp, to: client)
            if index == 16 {
                await #expect(throws: MinimalDNS.Error.serverFailure) { try await task.value }
                tasks[0].cancel()
                await #expect(throws: CancellationError.self) { try await tasks[0].value }
            } else {
                let fd = try await eventually { accept(listener, nil, nil) }
                connections.append(fd)
                _ = try await readBytes(fd, count: packet.count + 2)
            }
        }
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.result }
        for fd in connections {
            var byte: UInt8 = 0
            let eof = try await eventually { Int32(recv(fd, &byte, 1, Int32(MSG_DONTWAIT))) }
            #expect(eof == 0)
        }
    }

    @Test(arguments: FallbackCase.allCases)
    func fallback(_ scenario: FallbackCase) async throws {
        let udp = try udpSocket()
        defer { close(udp) }
        let port = try bindLoopback(udp)
#if canImport(Darwin)
        let listener = socket(AF_INET, SOCK_STREAM, 0)
#else
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
#endif
        try #require(listener >= 0)
        var listenerOpen = true
        defer { if listenerOpen { close(listener) } }
        _ = try bindLoopback(listener, port: port)
        try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
        if scenario == .refusedConnect {
            // On macOS a bound, non-listening socket can silently drop SYNs.
            close(listener)
            listenerOpen = false
        } else {
            try #require(listen(listener, 1) == 0)
        }

        let dns = try await MinimalDNS(servers: ["127.0.0.1"], port: port,
                                       logger: Logger(label: "fallback"))
        if scenario == .capacity {
            return try await checkCapacity(dns, udp: udp, listener: listener)
        }
        let lookup = Task { try await dns.lookup(name: "example.test") }
        defer { lookup.cancel() }
        var client = sockaddr_in()
        var query = try await receiveQuery(udp, from: &client)
        #expect(Array(query.suffix(8).prefix(2)) == [0x10, 0])
        if [.secondTC, .bothSilent, .secondUDP].contains(scenario) {
            query = try await receiveQuery(udp, from: &client)
            #expect(Array(query.suffix(8).prefix(2)) == [0x04, 0xd0])
        }
        if scenario == .secondUDP {
            query[2] |= 0x80
            try sendReply(query, from: udp, to: client)
            let results = try await lookup.value
            #expect(results.count == 1)
            return
        }
        if scenario != .bothSilent {
            query[2] |= 0x82
            query.removeLast() // TC with an incomplete OPT record
            try sendReply(query, from: udp, to: client)
        }
        if scenario == .refusedConnect {
            await #expect(throws: MinimalDNS.Error.serverFailure) { try await lookup.value }
            return
        }
        let fd = try await eventually { accept(listener, nil, nil) }
        defer { close(fd) }
        var byte: UInt8 = 0
        #expect(recv(udp, &byte, 1, Int32(MSG_DONTWAIT)) == -1) // TC skipped further UDP
        var prefix = try await readBytes(fd, count: 2)
        let length = Int(prefix[0]) << 8 | Int(prefix[1])
        try #require(length >= 12 && length < 512)
        var reply = try await readBytes(fd, count: length)
        reply[2] |= 0x80
        if scenario == .firstTC {
            // 256 compressed A records exceed even the larger UDP buffer.
            reply[6] = 1
            reply.removeLast(11) // replace OPT with the answer section
            reply[11] = 0
            for octet in UInt8.min...UInt8.max {
                reply += [0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, octet]
            }
            prefix = [UInt8(reply.count >> 8), UInt8(truncatingIfNeeded: reply.count)]
        }
        if scenario == .wrongID { reply[0] ^= 1 }
        if scenario == .tcpTC { reply[2] |= 2 }
#if canImport(Darwin)
        var enabled: Int32 = 1
        try #require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, 4) == 0)
        let flags = Int32(MSG_DONTWAIT)
#else
        let flags = Int32(MSG_DONTWAIT | MSG_NOSIGNAL)
#endif
        try #require(send(fd, prefix, 1, flags) == 1)
        // Race cancellation against delivery of the first byte, or allow
        // the client to rearm a read source for the second byte.
        if scenario != .cancelDuringReadiness {
            try await Task.sleep(for: .milliseconds(20))
        }
        switch scenario {
        case .cancel, .cancelDuringReadiness:
            lookup.cancel()
            await #expect(throws: CancellationError.self) { try await lookup.value }
        case .earlyEOF:
            try #require(shutdown(fd, Int32(SHUT_WR)) == 0)
            await #expect(throws: MinimalDNS.Error.serverFailure) { try await lookup.value }
        case .stalled:
            let partial = [prefix[1]] + reply.prefix(5)
            try #require(send(fd, partial, partial.count, flags) == partial.count)
            await #expect(throws: MinimalDNS.Error.timeout) { try await lookup.value }
        default:
            let rest = [prefix[1]] + reply
            try #require(send(fd, rest, rest.count, flags) == rest.count)
            if scenario == .wrongID {
                await #expect(throws: MinimalDNS.Error.serverFailure) { try await lookup.value }
            } else if scenario == .tcpTC {
                await #expect(throws: MinimalDNS.Error.truncated) { try await lookup.value }
            } else {
                let results = try await lookup.value
                #expect(results.count == 1)
                if scenario == .firstTC {
                    #expect(results.first?.records.count == 256)
                }
            }
        }
        // A completed lookup must release its connection while the resolver is alive.
        let eof = try await eventually {
            let count = recv(fd, &byte, 1, Int32(MSG_DONTWAIT))
            // Cancellation before consuming the first byte can cause a reset.
            if scenario == .cancelDuringReadiness && count < 0 && errno == ECONNRESET { return 0 }
            return Int32(count)
        }
        #expect(eof == 0)
        withExtendedLifetime(dns) {}
    }
}
