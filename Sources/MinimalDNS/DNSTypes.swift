import Foundation

public enum IPAddress: Sendable, Equatable, Hashable, CustomStringConvertible {
    case ipv4(String)
    case ipv6(String)

    public var description: String {
        switch self {
        case .ipv4(let address), .ipv6(let address):
            address
        }
    }
}

public struct DNSFlags: Sendable, Equatable, Hashable, OptionSet, CustomStringConvertible {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let response = DNSFlags(rawValue: 1 << 15)
    public static let authoritativeAnswer = DNSFlags(rawValue: 1 << 10)
    public static let truncated = DNSFlags(rawValue: 1 << 9)
    public static let recursionDesired = DNSFlags(rawValue: 1 << 8)
    public static let recursionAvailable = DNSFlags(rawValue: 1 << 7)
    public static let authenticData = DNSFlags(rawValue: 1 << 5)
    public static let checkingDisabled = DNSFlags(rawValue: 1 << 4)

    public var binaryValue: UInt16 {
        rawValue
    }

    public var description: String {
        var names: [String] = []
        if contains(.response) { names.append("QR") }
        if contains(.authoritativeAnswer) { names.append("AA") }
        if contains(.truncated) { names.append("TC") }
        if contains(.recursionDesired) { names.append("RD") }
        if contains(.recursionAvailable) { names.append("RA") }
        if contains(.authenticData) { names.append("AD") }
        if contains(.checkingDisabled) { names.append("CD") }
        return names.isEmpty ? "0" : names.joined(separator: "|")
    }
}

public enum DNSClass: Sendable, Equatable, Hashable, CustomStringConvertible {
    case internet

    init?(binaryValue: UInt16) {
        switch binaryValue {
        case 1:
            self = .internet
        default:
            return nil
        }
    }

    public var binaryValue: UInt16 {
        switch self {
        case .internet:
            1
        }
    }

    public var description: String {
        switch self {
        case .internet:
            "IN"
        }
    }
}

public enum DNSRecordType: Sendable, Equatable, Hashable, CustomStringConvertible {
    case a
    case aaaa
    case cname
    case mx
    case txt
    case srv
    case aname
    case ptr
    case soa
    case ns

    init?(binaryValue: UInt16) {
        switch binaryValue {
        case 1:
            self = .a
        case 2:
            self = .ns
        case 5:
            self = .cname
        case 6:
            self = .soa
        case 12:
            self = .ptr
        case 15:
            self = .mx
        case 16:
            self = .txt
        case 28:
            self = .aaaa
        case 33:
            self = .srv
        case 65305:
            self = .aname
        default:
            return nil
        }
    }

    public var binaryValue: UInt16 {
        switch self {
        case .a:
            1
        case .ns:
            2
        case .cname:
            5
        case .soa:
            6
        case .ptr:
            12
        case .mx:
            15
        case .txt:
            16
        case .aaaa:
            28
        case .srv:
            33
        case .aname:
            65305
        }
    }

    public var description: String {
        switch self {
        case .a:
            "A"
        case .aaaa:
            "AAAA"
        case .cname:
            "CNAME"
        case .mx:
            "MX"
        case .txt:
            "TXT"
        case .srv:
            "SRV"
        case .aname:
            "ANAME"
        case .ptr:
            "PTR"
        case .soa:
            "SOA"
        case .ns:
            "NS"
        }
    }
}

func makeUDPRequestPacketContents(
    transactionId: UInt16,
    flags: DNSFlags,
    name: [String],
    questions: [DNSQuestion],
    udpSize: UInt16 = 1232
) -> [UInt8] {
    var packet: [UInt8] = []
    packet.reserveCapacity(12 + (questions.count * 32) + 11)

    packet.append(contentsOf: bytes(of: transactionId))
    packet.append(contentsOf: bytes(of: flags.binaryValue))
    packet.append(contentsOf: bytes(of: UInt16(questions.count)))
    packet.append(contentsOf: bytes(of: UInt16(0)))
    packet.append(contentsOf: bytes(of: UInt16(0)))
    packet.append(contentsOf: bytes(of: UInt16(1)))

    let encodedName = encodeDNSName(name)
    for question in questions {
        packet.append(contentsOf: encodedName)
        packet.append(contentsOf: bytes(of: question.recordType.binaryValue))
        packet.append(contentsOf: bytes(of: question.dnsClass.binaryValue))
    }

    // EDNS(0) OPT pseudo-record advertising the UDP payload size.
    packet.append(0)
    packet.append(contentsOf: bytes(of: UInt16(41)))
    packet.append(contentsOf: bytes(of: udpSize))
    packet.append(contentsOf: bytes(of: UInt32(0)))
    packet.append(contentsOf: bytes(of: UInt16(0)))

    return packet
}

private func encodeDNSName(_ labels: [String]) -> [UInt8] {
    var result: [UInt8] = []
    for label in labels {
        let labelBytes = Array(label.utf8)
        precondition(labelBytes.count <= 63, "DNS label exceeds 63 octets")
        result.append(UInt8(labelBytes.count))
        result.append(contentsOf: labelBytes)
    }
    result.append(0)
    return result
}

private func bytes(of value: UInt16) -> [UInt8] {
    [
        UInt8((value >> 8) & 0xff),
        UInt8(value & 0xff)
    ]
}

private func bytes(of value: UInt32) -> [UInt8] {
    [
        UInt8((value >> 24) & 0xff),
        UInt8((value >> 16) & 0xff),
        UInt8((value >> 8) & 0xff),
        UInt8(value & 0xff)
    ]
}

public struct DNSQuestion: Sendable, Equatable, Hashable, Comparable, CustomStringConvertible {
    public let dnsClass: DNSClass
    public let recordType: DNSRecordType

    public init(dnsClass: DNSClass = .internet, recordType: DNSRecordType) {
        self.dnsClass = dnsClass
        self.recordType = recordType
    }

    init?(binaryClass: UInt16, binaryType: UInt16) {
        guard let dnsClass = DNSClass(binaryValue: binaryClass),
              let recordType = DNSRecordType(binaryValue: binaryType) else {
            return nil
        }
        self.init(dnsClass: dnsClass, recordType: recordType)
    }

    public static func < (lhs: DNSQuestion, rhs: DNSQuestion) -> Bool {
        if lhs.dnsClass.binaryValue != rhs.dnsClass.binaryValue {
            return lhs.dnsClass.binaryValue < rhs.dnsClass.binaryValue
        }
        return lhs.recordType.binaryValue < rhs.recordType.binaryValue
    }

    public var description: String {
        "\(dnsClass) \(recordType)"
    }
}

public struct DNSRequest: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let name: [String]
    public let questions: Set<DNSQuestion>

    public init(name: [String], questions: Set<DNSQuestion>) {
        self.name = name
        self.questions = questions
    }

    public var description: String {
        let renderedQuestions = questions
            .map(\.description)
            .sorted()
            .joined(separator: ", ")
        return "\(name.joined(separator: ".")) [\(renderedQuestions)]"
    }
}

public enum DNSResponseCode: Sendable, Equatable, Hashable, CustomStringConvertible {
    case success([DNSResult])
    case formatError
    case serverFailure
    case nameError
    case notImplemented
    case refused
    case unknown(code: UInt8)

    public var description: String {
        switch self {
        case .success(let results):
            let renderedResults = results.map(\.description).joined(separator: ", ")
            return "NOERROR [\(renderedResults)]"
        case .formatError:
            return "FORMERR"
        case .serverFailure:
            return "SERVFAIL"
        case .nameError:
            return "NXDOMAIN"
        case .notImplemented:
            return "NOTIMP"
        case .refused:
            return "REFUSED"
        case .unknown(let code):
            return "RCODE \(code)"
        }
    }
}

public struct DNSResponse: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let transactionID: UInt16
    public let rawFlags: UInt16
    public let flags: DNSFlags
    public let code: DNSResponseCode
    public let questionCount: UInt16
    public let answerCount: UInt16
    public let authorityCount: UInt16
    public let additionalCount: UInt16
    public let authorityRecords: [DNSRecord]
    public let additionalRecords: [DNSRecord]

    public init(
        transactionID: UInt16,
        rawFlags: UInt16,
        flags: DNSFlags,
        code: DNSResponseCode,
        questionCount: UInt16 = 0,
        answerCount: UInt16 = 0,
        authorityCount: UInt16 = 0,
        additionalCount: UInt16 = 0,
        authorityRecords: [DNSRecord] = [],
        additionalRecords: [DNSRecord] = []
    ) {
        self.transactionID = transactionID
        self.rawFlags = rawFlags
        self.flags = flags
        self.code = code
        self.questionCount = questionCount
        self.answerCount = answerCount
        self.authorityCount = authorityCount
        self.additionalCount = additionalCount
        self.authorityRecords = authorityRecords
        self.additionalRecords = additionalRecords
    }

    /// Returns nil for malformed packets. A server FORMERR remains a valid response.
    public init?(packet: [UInt8]) {
        var parser = DNSPacketParser(packet)
        guard let parsed = parser.parse() else { return nil }
        self.init(parsed: parsed)
    }

    fileprivate init(parsed: DNSPacketParser.ParsedResponse) {
        let code: DNSResponseCode
        switch parsed.responseCode {
        case 0:
            let results = parsed.questions.map { question in
                DNSResult(name: question.name, question: question.question, allRecords: parsed.answerRecords)
            }
            code = .success(results)
        case 1:
            code = .formatError
        case 2:
            code = .serverFailure
        case 3:
            code = .nameError
        case 4:
            code = .notImplemented
        case 5:
            code = .refused
        default:
            code = .unknown(code: parsed.responseCode)
        }
        self.init(
            transactionID: parsed.transactionID,
            rawFlags: parsed.rawFlags,
            flags: parsed.flags,
            code: code,
            questionCount: parsed.questionCount,
            answerCount: parsed.answerCount,
            authorityCount: parsed.authorityCount,
            additionalCount: parsed.additionalCount,
            authorityRecords: parsed.authorityRecords,
            additionalRecords: parsed.additionalRecords
        )
    }

    public var description: String {
        "txid=\(transactionID) rawFlags=0x\(String(rawFlags, radix: 16, uppercase: true)) flags=\(flags) qd=\(questionCount) an=\(answerCount) ns=\(authorityCount) ar=\(additionalCount) \(code) authority=\(authorityRecords.count) additional=\(additionalRecords.count)"
    }
}

// Preserve the echoed questions even for error responses, whose code carries no results.
struct DNSReply: Sendable {
    let response: DNSResponse
    private let questions: [DNSPacketParser.ParsedQuestion]

    init?(packet: [UInt8]) {
        var parser = DNSPacketParser(packet)
        guard let parsed = parser.parse(skipTruncatedRecords: true), parsed.flags.contains(.response),
              parsed.rawFlags & 0x7800 == 0 else { return nil } // Standard query opcode
        response = DNSResponse(parsed: parsed)
        questions = parsed.questions
    }

    func matches(_ request: DNSRequest) -> Bool {
        guard questions.count == request.questions.count else { return false }
        var remaining = request.questions
        for echoed in questions {
            guard dnsNamesEqual(echoed.name, request.name),
                  remaining.remove(echoed.question) != nil else { return false }
        }
        return true
    }
}

// DNS folds only ASCII letters. Keep label boundaries and all other octets intact.
private func dnsNamesEqual(_ lhs: [String], _ rhs: [String]) -> Bool {
    func folded(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
    return lhs.elementsEqual(rhs) { a, b in
        a.utf8.elementsEqual(b.utf8) { folded($0) == folded($1) }
    }
}

public struct DNSResult: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let name: [String]
    public let question: DNSQuestion
    public let records: [DNSRecord]

    public var ttl: UInt32 {
        records.map(\.ttl).min() ?? 0
    }

    public init(name: [String], question: DNSQuestion, records: [DNSRecord]) {
        self.name = name
        self.question = question
        self.records = records
    }

    fileprivate init(name: [String], question: DNSQuestion, allRecords: [DNSRecord]) {
        self.name = name
        self.question = question
        self.records = allRecords.compactMap { record in
            guard dnsNamesEqual(record.name, name) else {
                return nil
            }
            if record.matches(question: question) || record.isAliasLike {
                return record
            }
            return nil
        }
    }

    public var description: String {
        let renderedRecords = records.map(\.description).joined(separator: ", ")
        return "\(name.joined(separator: ".")) \(question): [\(renderedRecords)]"
    }
}

public struct DNSRecord: Sendable, Equatable, Hashable, CustomStringConvertible {
    public enum Value: Sendable, Equatable, Hashable, CustomStringConvertible {
    case a(IPAddress)
    case aaaa(IPAddress)
    case cname(String)
    case mx(preference: UInt16, exchange: String)
    case txt([String])
    case srv(priority: UInt16, weight: UInt16, port: UInt16, target: String)
    case aname(String)
    case ptr(String)
    case soa(
        primaryNS: String,
        responsibleMailbox: String,
        serial: UInt32,
        refresh: UInt32,
        retry: UInt32,
        expire: UInt32,
        minimum: UInt32
    )
    case ns(String)

        public var description: String {
            switch self {
            case .a(let address):
                "A \(address)"
            case .aaaa(let address):
                "AAAA \(address)"
            case .cname(let host):
                "CNAME \(host)"
            case .mx(let preference, let exchange):
                "MX \(preference) \(exchange)"
            case .txt(let strings):
                "TXT \(strings.joined(separator: " "))"
            case .srv(let priority, let weight, let port, let target):
                "SRV \(priority) \(weight) \(port) \(target)"
            case .aname(let host):
                "ANAME \(host)"
            case .ptr(let host):
                "PTR \(host)"
            case .soa(let primaryNS, let responsibleMailbox, let serial, let refresh, let retry, let expire, let minimum):
                "SOA \(primaryNS) \(responsibleMailbox) \(serial) \(refresh) \(retry) \(expire) \(minimum)"
            case .ns(let host):
                "NS \(host)"
            }
        }
    }

    public let name: [String]
    public let question: DNSQuestion
    public let ttl: UInt32
    public let value: Value

    public init(name: [String], question: DNSQuestion, ttl: UInt32, value: Value) {
        self.name = name
        self.question = question
        self.ttl = ttl
        self.value = value
    }

    fileprivate func matches(question: DNSQuestion) -> Bool {
        self.question == question
    }

    fileprivate var isAliasLike: Bool {
        switch value {
        case .cname, .aname:
            true
        default:
            false
        }
    }

    public var description: String {
        "\(name.joined(separator: ".")) \(ttl) \(question) \(value)"
    }
}

private struct DNSPacketParser {
    struct ParsedQuestion {
        let name: [String]
        let question: DNSQuestion
    }

    struct ParsedResponse {
        let transactionID: UInt16
        let rawFlags: UInt16
        let flags: DNSFlags
        let responseCode: UInt8
        let questionCount: UInt16
        let answerCount: UInt16
        let authorityCount: UInt16
        let additionalCount: UInt16
        let questions: [ParsedQuestion]
        let answerRecords: [DNSRecord]
        let authorityRecords: [DNSRecord]
        let additionalRecords: [DNSRecord]
    }

    let packet: [UInt8]
    var offset: Int = 0

    init(_ packet: [UInt8]) {
        self.packet = packet
    }

    mutating func parse(skipTruncatedRecords: Bool = false) -> ParsedResponse? {
        guard let transactionID = readUInt16() else { return nil }
        guard let flags = readUInt16(),
              let questionCount = readUInt16(),
              let answerCount = readUInt16(),
              let authorityCount = readUInt16(),
              let additionalCount = readUInt16() else {
            return nil
        }

        var questions: [ParsedQuestion] = []
        for _ in 0..<questionCount {
            guard let name = readName(),
                  let type = readUInt16(),
                  let dnsClass = readUInt16(),
                  let question = DNSQuestion(binaryClass: dnsClass, binaryType: type) else {
                return nil
            }
            questions.append(.init(name: name, question: question))
        }

        // TC can cut off a record. Still require the complete echoed questions
        // for matching, but never consume or cache partial answer data.
        if skipTruncatedRecords && DNSFlags(rawValue: flags).contains(.truncated) {
            return ParsedResponse(transactionID: transactionID, rawFlags: flags,
                                  flags: DNSFlags(rawValue: flags), responseCode: UInt8(flags & 0xf),
                                  questionCount: questionCount, answerCount: answerCount,
                                  authorityCount: authorityCount, additionalCount: additionalCount,
                                  questions: questions, answerRecords: [], authorityRecords: [],
                                  additionalRecords: [])
        }

        var answerRecords: [DNSRecord] = []
        for _ in 0..<answerCount {
            guard let answer = readResourceRecord() else {
                return nil
            }
            if let answer {
                answerRecords.append(answer)
            }
        }

        var authorityRecords: [DNSRecord] = []
        for _ in 0..<authorityCount {
            guard let authority = readResourceRecord() else {
                return nil
            }
            if let authority {
                authorityRecords.append(authority)
            }
        }

        var additionalRecords: [DNSRecord] = []
        for _ in 0..<additionalCount {
            guard let additional = readResourceRecord() else {
                return nil
            }
            if let additional {
                additionalRecords.append(additional)
            }
        }

        guard offset == packet.count else { return nil }
        return ParsedResponse(
            transactionID: transactionID,
            rawFlags: flags,
            flags: DNSFlags(rawValue: flags),
            responseCode: UInt8(flags & 0x000f),
            questionCount: questionCount,
            answerCount: answerCount,
            authorityCount: authorityCount,
            additionalCount: additionalCount,
            questions: questions,
            answerRecords: answerRecords,
            authorityRecords: authorityRecords,
            additionalRecords: additionalRecords
        )
    }

    mutating func readResourceRecord() -> DNSRecord?? {
        guard let name = readName(),
              let typeValue = readUInt16(),
              let classValue = readUInt16(),
              let ttl = readUInt32(),
              let rdLength = readUInt16() else {
            return nil
        }

        let rdataStart = offset
        guard rdataStart + Int(rdLength) <= packet.count else {
            return nil
        }

        defer { offset = rdataStart + Int(rdLength) }

        guard let type = DNSRecordType(binaryValue: typeValue),
              let dnsClass = DNSClass(binaryValue: classValue) else {
            return .some(nil)
        }

        let question = DNSQuestion(dnsClass: dnsClass, recordType: type)

        let recordValue: DNSRecord.Value?
        switch type {
        case .a:
            guard rdLength == 4 else { return nil }
            offset += 4
            recordValue = .a(.ipv4(packet[rdataStart..<rdataStart + 4].map(String.init).joined(separator: ".")))
        case .aaaa:
            guard rdLength == 16 else { return nil }
            offset += 16
            let groups = stride(from: rdataStart, to: rdataStart + 16, by: 2).map { idx in
                String(format: "%x", Int(packet[idx]) << 8 | Int(packet[idx + 1]))
            }
            recordValue = .aaaa(.ipv6(groups.joined(separator: ":")))
        case .cname:
            guard let cname = readName() else { return nil }
            recordValue = .cname(cname.joined(separator: "."))
        case .mx:
            guard let preference = readUInt16(),
                  let exchange = readName() else {
                return nil
            }
            recordValue = .mx(preference: preference, exchange: exchange.joined(separator: "."))
        case .txt:
            guard let strings = readTXTStrings(length: Int(rdLength)) else { return nil }
            recordValue = .txt(strings)
        case .srv:
            guard let priority = readUInt16(),
                  let weight = readUInt16(),
                  let port = readUInt16(),
                  let target = readName() else {
                return nil
            }
            recordValue = .srv(priority: priority, weight: weight, port: port, target: target.joined(separator: "."))
        case .aname:
            guard let host = readName() else { return nil }
            recordValue = .aname(host.joined(separator: "."))
        case .ptr:
            guard let host = readName() else { return nil }
            recordValue = .ptr(host.joined(separator: "."))
        case .soa:
            guard let primaryNS = readName(),
                  let responsibleMailbox = readName(),
                  let serial = readUInt32(),
                  let refresh = readUInt32(),
                  let retry = readUInt32(),
                  let expire = readUInt32(),
                  let minimum = readUInt32() else {
                return nil
            }
            recordValue = .soa(
                primaryNS: primaryNS.joined(separator: "."),
                responsibleMailbox: responsibleMailbox.joined(separator: "."),
                serial: serial,
                refresh: refresh,
                retry: retry,
                expire: expire,
                minimum: minimum
            )
        case .ns:
            guard let host = readName() else { return nil }
            recordValue = .ns(host.joined(separator: "."))
        }

        guard offset == rdataStart + Int(rdLength) else { return nil }
        guard let recordValue else {
            return .some(nil)
        }
        return .some(DNSRecord(name: name, question: question, ttl: ttl, value: recordValue))
    }

    mutating func readTXTStrings(length: Int) -> [String]? {
        let end = offset + length
        var strings: [String] = []

        while offset < end {
            let count = Int(packet[offset])
            offset += 1
            guard offset + count <= end else { return nil }
            let bytes = packet[offset..<offset + count]
            strings.append(String(decoding: bytes, as: UTF8.self))
            offset += count
        }

        return strings
    }

    mutating func readName() -> [String]? {
        readName(at: &offset, depth: 0)
    }

    func readName(at offset: inout Int, depth: Int) -> [String]? {
        guard depth < 20 else { return nil }

        var labels: [String] = []
        while offset < packet.count {
            let length = packet[offset]
            offset += 1

            if length == 0 {
                return labels
            }

            if length & 0xc0 == 0xc0 {
                guard offset < packet.count else { return nil }
                let pointer = (Int(length & 0x3f) << 8) | Int(packet[offset])
                offset += 1
                guard pointer < offset - 2 else { return nil }
                var pointedOffset = pointer
                guard let pointedLabels = readName(at: &pointedOffset, depth: depth + 1) else {
                    return nil
                }
                labels.append(contentsOf: pointedLabels)
                return labels
            }

            let count = Int(length)
            guard count <= 63, offset + count <= packet.count else { return nil }
            let bytes = packet[offset..<offset + count]
            labels.append(String(decoding: bytes, as: UTF8.self))
            offset += count
        }

        return nil
    }

    mutating func readUInt16() -> UInt16? {
        guard offset + 2 <= packet.count else { return nil }
        let value = (UInt16(packet[offset]) << 8) | UInt16(packet[offset + 1])
        offset += 2
        return value
    }

    mutating func readUInt32() -> UInt32? {
        guard offset + 4 <= packet.count else { return nil }
        let value =
            (UInt32(packet[offset]) << 24) |
            (UInt32(packet[offset + 1]) << 16) |
            (UInt32(packet[offset + 2]) << 8) |
            UInt32(packet[offset + 3])
        offset += 4
        return value
    }
}
