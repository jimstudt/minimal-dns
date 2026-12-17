import Dispatch

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One query per connection. Copy the connected UDP peer so TCP uses the
/// exact same address and port without a second, potentially blocking lookup.
struct TCPExchange: Sendable {
    private var peer = sockaddr_storage()
    private var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
    private let deadline = ContinuousClock.now + .seconds(2)
    private let failure = MinimalDNS.Error.serverFailure

    init(udp: Int32) throws {
        let status = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(udp, $0, &length)
            }
        }
        guard status == 0 else { throw failure }
    }

    func query(_ request: DNSRequest) async throws -> DNSResponse {
        let id = UInt16.random(in: .min ... .max)
        let packet = makeUDPRequestPacketContents(transactionId: id, flags: [.recursionDesired],
                                                  name: request.name, questions: request.questions.sorted())
        guard let size = UInt16(exactly: packet.count) else { throw failure }
        let frame = [UInt8(size >> 8), UInt8(truncatingIfNeeded: size)] + packet
        try checkDeadline()
#if canImport(Darwin)
        let fd = socket(Int32(peer.ss_family), SOCK_STREAM, 0)
#else
        let fd = socket(Int32(peer.ss_family), Int32(SOCK_STREAM.rawValue), 0)
#endif
        guard fd >= 0 else { throw failure }
        // Only this scope closes the socket. Each readiness wait drains its
        // Dispatch source before returning, even on timeout or cancellation.
        defer { close(fd) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw failure }
#if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else { throw failure }
#endif
        try await startConnection(fd)
        try await writeAll(fd, frame.span)
        let prefix = try await readExactly(fd, count: 2)
        let count = Int(prefix[0]) << 8 | Int(prefix[1])
        guard count >= 12 else { throw failure }
        let body = try await readExactly(fd, count: count)
        guard let reply = DNSReply(packet: body), reply.response.transactionID == id,
              reply.matches(request) else { throw failure }
        guard !reply.response.flags.contains(.truncated) else { throw MinimalDNS.Error.truncated }
        return reply.response
    }

    private func checkDeadline() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw MinimalDNS.Error.timeout }
    }

    // Only cancel() crosses concurrency domains. Dispatch permits concurrent,
    // repeated cancellation and invokes the cancellation handler exactly once.
    private final class Readiness: @unchecked Sendable {
        private let source: any DispatchSourceProtocol

        init(_ fd: Int32, writing: Bool) {
            if writing {
                source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .global())
            } else {
                source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
            }
        }

        func suspendUntilReady(deadline: ContinuousClock.Instant) async {
            defer { withExtendedLifetime(self) {} }
            let timeout = Task {
                try await Task.sleep(until: deadline, clock: .continuous)
                source.cancel()
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    source.setEventHandler { [weak self] in self?.source.cancel() }
                    // Only resume once Dispatch has relinquished the descriptor.
                    source.setCancelHandler { continuation.resume() }
                    source.activate()
                }
            } onCancel: {
                self.source.cancel()
            }
            timeout.cancel()
            _ = await timeout.result
        }
    }

    private func waitForSocketReadiness(_ fd: Int32, writing: Bool) async throws {
        try checkDeadline()
        await Readiness(fd, writing: writing).suspendUntilReady(deadline: deadline)
        // Readiness, cancellation and timeout all converge on source cancellation.
        try checkDeadline()
    }

    private func startConnection(_ fd: Int32) async throws {
        var address = peer
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        if status == 0 { return }
        guard errno == EINPROGRESS else { throw failure }
        try await waitForSocketReadiness(fd, writing: true)
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw failure }
    }

    private func writeAll(_ fd: Int32, _ bytes: borrowing Span<UInt8>) async throws {
#if canImport(Darwin)
        let flags: Int32 = 0 // SO_NOSIGPIPE is set on the socket
#else
        let flags = Int32(MSG_NOSIGNAL)
#endif
        var offset = 0
        while offset < bytes.count {
            try checkDeadline()
            let sent = bytes.withUnsafeBytes { buffer in
                send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, flags)
            }
            if sent > 0 {
                offset += sent
            } else if sent == 0 {
                throw failure
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try await waitForSocketReadiness(fd, writing: true)
            } else if errno != EINTR {
                throw failure
            }
        }
    }

    private func readExactly(_ fd: Int32, count: Int) async throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            try checkDeadline()
            let received = bytes.withUnsafeMutableBytes { buffer in
                recv(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
            }
            if received > 0 {
                offset += received
            } else if received == 0 {
                throw failure // EOF before the complete frame
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try await waitForSocketReadiness(fd, writing: false)
            } else if errno != EINTR {
                throw failure
            }
        }
        return bytes
    }
}
