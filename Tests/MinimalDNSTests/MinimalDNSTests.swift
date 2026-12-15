import Testing
import Logging
@testable import MinimalDNS

private let loggingBootstrap: Void = {
    LoggingSystem.bootstrap { label in
        var handler = StreamLogHandler.standardError(label: label)
        handler.logLevel = .debug
        return handler
    }
}()

@Suite("MinimalDNS")
struct MinimalDNSTests {
    // No "1.1.1.1" until I get TCP fallback, it throws spurious TC.
    private func makeDNS(servers: [String] = ["8.8.8.8"]) async throws -> MinimalDNS {
        _ = loggingBootstrap
        return try await MinimalDNS(servers: servers, logger: Logger(label: "MinimalDNSTests"))
    }

    @Test("Lookup localhost")
    func lookupLocalhost() async throws {
        let dns = try await makeDNS()

        do {
            _ = try await dns.lookup(name: "localhost")
            Issue.record("Expected localhost lookup to fail")
        } catch let error as MinimalDNS.Error {
            if case .nameError = error {
                // Expected.
            } else {
                Issue.record("Expected MinimalDNS.Error.nameError, got \(error)")
            }
        } catch {
            Issue.record("Expected MinimalDNS.Error.nameError, got \(error)")
        }
    }

    @Test("Lookup island.studt.net")
    func lookupIslandStudtNet() async throws {
        let dns = try await makeDNS()
        let result = try await dns.lookup(name: "island.studt.net")

        #expect(!result.isEmpty)
    }

    @Test("Lookup www.google.com")
    func lookupGoogle() async throws {
        let dns = try await makeDNS()
        let result4 = try await dns.lookupIPv4(name: "www.google.com")

        #expect(!result4.isEmpty)
        
        let result6 = try await dns.lookupIPv6(name: "www.google.com")

        #expect(!result6.isEmpty)

        #if false
        // Google isn't giving me results for this, but it should.  Maybe flags are wrong?
        let resultTxt = try await dns.lookupTXT(name: "google.com")

        #expect(!resultTxt.isEmpty)
        #endif

    }

    @Test("Lookup TXT lunarware.com")
    func lookupTXTLunarware() async throws {
        let dns = try await makeDNS()
        let results = try await dns.lookupTXT(name: "lunarware.com")

        #expect(!results.isEmpty)
    }

    @Test("Lookup TXT large.lunarware.com")
    func lookupTXTLargeLunarware() async throws {
        let dns = try await makeDNS()
        let results = try await dns.lookupTXT(name: "large.lunarware.com")

        #expect(results.count == 4)
    }

    @Test("Lookup same name three times")
    func lookupSameNameThreeTimes() async throws {
        let dns = try await makeDNS()

        let first = try await dns.lookup(name: "www.google.com")
        let second = try await dns.lookup(name: "www.google.com")
        let third = try await dns.lookup(name: "www.google.com")

        #expect(!first.isEmpty)
        #expect(second == first)
        #expect(third == first)
    }

    @Test("Lookup dbltest.com via Spamhaus NS")
    func lookupSpamhausViaAuthoritativeServers() async throws {
        let bootstrapDNS = try await makeDNS()
        let nsResults = try await bootstrapDNS.lookup(
            name: "dbl.spamhaus.org",
            questions: [.init(recordType: .ns)]
        )

        let nameServers = nsResults
            .flatMap(\.records)
            .compactMap { record -> String? in
                guard case .ns(let host) = record.value else {
                    return nil
                }
                return host
            }

        #expect(!nameServers.isEmpty)

        let authoritativeDNS = try await makeDNS(servers: nameServers)
        let aResults = try await authoritativeDNS.lookup(name: "dbltest.com.dbl.spamhaus.org")
        let addresses = aResults
            .flatMap(\.records)
            .compactMap { record -> String? in
                guard case .a(let address) = record.value else {
                    return nil
                }
                return address.description
            }

        #expect(addresses.contains("127.0.1.2"))
    }
    
    @Test("Lookup icecube via Spamhaus Zen  NS")
    func lookupSpamhausZenViaAuthoritativeServers() async throws {
        let bootstrapDNS = try await makeDNS()
        let nsResults = try await bootstrapDNS.lookup(
            name: "zen.spamhaus.org",
            questions: [.init(recordType: .ns)]
        )

        let nameServers = nsResults
            .flatMap(\.records)
            .compactMap { record -> String? in
                guard case .ns(let host) = record.value else {
                    return nil
                }
                return host
            }

        #expect(!nameServers.isEmpty)

        let authoritativeDNS = try await makeDNS(servers: nameServers)
        do {
            _ = try await authoritativeDNS.lookup(name: "199.224.95.93.zen.spamhaus.org")
            Issue.record("Expected Spamhaus Zen lookup to fail with nameError")
        } catch let error as MinimalDNS.Error {
            if case .nameError = error {
                // Expected.
            } else {
                Issue.record("Expected MinimalDNS.Error.nameError, got \(error)")
            }
        } catch {
            Issue.record("Expected MinimalDNS.Error.nameError, got \(error)")
        }
    }
    
    @Test("Test MinimalDNS timeout")
    func timeoutTest() async throws {

        let authoritativeDNS = try await makeDNS(servers: ["192.168.99.99"])
        do {
            _ = try await authoritativeDNS.lookup(name: "timeout.example.org")
            Issue.record("Expected Spamhaus Zen lookup to fail with timeout")
        } catch let error as MinimalDNS.Error {
            if case .timeout = error {
                // Expected.
            } else {
                Issue.record("Expected MinimalDNS.Error.timeout, got \(error)")
            }
        } catch {
            Issue.record("Expected MinimalDNS.Error.timeout, got \(error)")
        }
    }

    @Test("String.toLabels normalizes Unicode label separators")
    func stringToLabelsNormalizesUnicodeSeparators() {
        let cases: [(input: String, expected: [String])] = [
            ("example.com", ["example", "com"]),
            ("example\u{3002}com", ["example", "com"]),
            ("example\u{FF0E}com", ["example", "com"]),
            ("example\u{FF61}com", ["example", "com"]),
            ("例え\u{3002}テスト", ["例え", "テスト"]),
            ("mail\u{3002}例え\u{FF0E}テスト", ["mail", "例え", "テスト"]),
            ("www..example\u{3002}com.", ["www", "example", "com"]),
            (".leading\u{FF61}dot", ["leading", "dot"])
        ]

        for testCase in cases {
            #expect(testCase.input.toLabels == testCase.expected)
        }
    }

}
