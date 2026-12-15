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
    private func bindLoopback(_ server: Int32) throws -> UInt16 {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let bound = withAddress(&address) { bind(server, $0, $1) }
        try #require(bound == 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withAddress(&address) { ptr, _ in getsockname(server, ptr, &length) }
        try #require(status == 0)

        return UInt16(bigEndian: address.sin_port)
    }

    @Test(.timeLimit(.minutes(1)))
    func idleResolversAllowTimeouts() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let port = try bindLoopback(server)
        let resolvers = try (0..<64).map { _ in
            try Resolver(server: "127.0.0.1", port: port, logger: Logger(label: "UDPTransportTests"))
        }
        defer { withExtendedLifetime(resolvers) {} }
        let request = DNSRequest(name: ["example", "test"], questions: [.init(recordType: .a)])
        guard case .timeout = await resolvers[0].resolve(request, timeout: 0.05) else {
            Issue.record("Expected a timeout with a silent loopback server")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func failedSendThenReplyAndShutdown() async throws {
        let server = try udpSocket()
        defer { close(server) }
        let port = try bindLoopback(server)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        var client = sockaddr_in()
        do {
            let resolver = try Resolver(server: "127.0.0.1", port: port,
                                        logger: Logger(label: "UDPTransportTests"))
            let questions: Set<DNSQuestion> = [DNSQuestion(recordType: .a)]
            // Force EMSGSIZE without depending on routing or an external server.
            let labels = Array(repeating: String(repeating: "x", count: 63), count: 1024)
            let oversized = DNSRequest(name: labels, questions: questions)
            guard case .result(let failure) = await resolver.resolve(oversized),
                  case .serverFailure = failure.code else {
                Issue.record("Expected a send failure")
                return
            }

            let request = DNSRequest(name: ["example", "test"], questions: questions)
            async let response = resolver.resolve(request, timeout: 3)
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

            // An empty datagram must not shut down the reader.
            let empty = withAddress(&client) { sendto(server, &packet, 0, 0, $0, $1) }
            try #require(empty == 0)
            packet[2] |= 0x80
            let sent = withAddress(&client) { sendto(server, &packet, count, 0, $0, $1) }
            try #require(sent == count)
            guard case .result(let reply) = await response, case .success = reply.code else {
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
