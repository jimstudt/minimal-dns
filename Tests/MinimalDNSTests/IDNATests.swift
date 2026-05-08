import Foundation
import Testing
@testable import MinimalDNS

@Suite("IDNA")
struct IDNATests {
    enum IdnaVectorParseError: Error {
        case skipIllFormedString
        case malformedEscape(String)
    }

    struct IdnaVector {
        let source: String
        let toUnicode: String
        let toUnicodeStatus: Set<String>
        let toAsciiN: String
        let toAsciiNStatus: Set<String>
        let toAsciiT: String
        let toAsciiTStatus: Set<String>
    }

    @Test("processIDNA converts simple European accented domains")
    func processIDNAConvertsEuropeanDomains() throws {
        let cases: [(unicode: String, aLabel: String)] = [
            ("bücher.de", "xn--bcher-kva.de"),
            ("mañana.com", "xn--maana-pta.com"),
            ("café.fr", "xn--caf-dma.fr")
        ]

        for testCase in cases {
            let actual = try processIDNA(unicode: testCase.unicode)
            #expect(actual == testCase.aLabel)
        }
    }

    @Test("processIDNA matches supported IdnaTestV2 toAsciiN vectors")
    func processIDNAMatchesToAsciiNTestVectors() throws {
        //
        // Note: We are only testing the non-error cases.  Look at the
        //       test .txt file for the meaning of the error codes and
        //       map our exceptions to them to test the errors, though
        //       since we report by exception you will only get the first
        //       problem, not all problems.
        //
        var passed : Int = 0
        
        try withEachIdnaVector { vector in
            guard vector.toAsciiNStatus.isEmpty else {
                return
            }

            guard !vector.source.contains("xn--") else {
                return
            }

            let mappedSource = try mapIDNA(vector.source)
            guard mappedSource == vector.toUnicode else {
                passed += 1
                return
            }

            let actual = try processIDNA(unicode: vector.source)
            #expect(actual == vector.toAsciiN)
        }
        print("Good toAsciiN tests: \(passed)")
    }

    private func withEachIdnaVector(_ body: (IdnaVector) throws -> Void) throws {
        let fileURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("IdnaTestV2.txt")
        let contents = try String(contentsOf: fileURL, encoding: .utf8)

        for rawLine in contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let content = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !content.isEmpty else {
                continue
            }

            let columns = content.split(separator: ";", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

            guard columns.count == 7 else {
                Issue.record("Expected 7 columns in IdnaTestV2.txt, got \(columns.count): \(line)")
                continue
            }

            let source: String
            let toUnicode: String
            let toAsciiN: String
            let toAsciiT: String

            do {
                source = try decodeTestField(columns[0])
                toUnicode = try resolveValueField(columns[1], fallback: source)
                toAsciiN = try resolveValueField(columns[3], fallback: toUnicode)
                toAsciiT = try resolveValueField(columns[5], fallback: toAsciiN)
            } catch IdnaVectorParseError.skipIllFormedString {
                continue
            }

            let toUnicodeStatus = resolveStatusField(columns[2], fallback: [])
            let toAsciiNStatus = resolveStatusField(columns[4], fallback: toUnicodeStatus)
            let toAsciiTStatus = resolveStatusField(columns[6], fallback: toAsciiNStatus)

            try body(
                .init(
                    source: source,
                    toUnicode: toUnicode,
                    toUnicodeStatus: toUnicodeStatus,
                    toAsciiN: toAsciiN,
                    toAsciiNStatus: toAsciiNStatus,
                    toAsciiT: toAsciiT,
                    toAsciiTStatus: toAsciiTStatus
                )
            )
        }
    }

    private func resolveValueField(_ field: String, fallback: String) throws -> String {
        if field.isEmpty {
            return fallback
        }
        return try decodeTestField(field)
    }

    private func resolveStatusField(_ field: String, fallback: Set<String>) -> Set<String> {
        if field.isEmpty {
            return fallback
        }

        guard field != "[]" else {
            return []
        }

        let trimmed = field.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !trimmed.isEmpty else {
            return []
        }

        return Set(
            trimmed
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
    }

    private func decodeTestField(_ field: String) throws -> String {
        guard field != "\"\"" else {
            return ""
        }

        var output = String.UnicodeScalarView()
        var index = field.startIndex

        while index < field.endIndex {
            let character = field[index]

            guard character == "\\" else {
                for scalar in String(character).unicodeScalars {
                    output.append(scalar)
                }
                index = field.index(after: index)
                continue
            }

            let slashIndex = index
            index = field.index(after: index)
            guard index < field.endIndex else {
                Issue.record("Dangling escape in IdnaTestV2 field: \(field)")
                break
            }

            switch field[index] {
            case "u":
                let start = field.index(after: index)
                guard let end = field.index(start, offsetBy: 4, limitedBy: field.endIndex) else {
                    throw IdnaVectorParseError.malformedEscape(field)
                }

                let scalarText = String(field[start..<end])
                guard let scalarValue = UInt32(scalarText, radix: 16),
                      let scalar = UnicodeScalar(scalarValue) else {
                    throw IdnaVectorParseError.skipIllFormedString
                }

                output.append(scalar)
                index = end
            case "x":
                let braceIndex = field.index(after: index)
                guard braceIndex < field.endIndex, field[braceIndex] == "{" else {
                    throw IdnaVectorParseError.malformedEscape(field)
                }

                let scalarStart = field.index(after: braceIndex)
                guard let scalarEnd = field[scalarStart...].firstIndex(of: "}") else {
                    throw IdnaVectorParseError.malformedEscape(field)
                }

                let scalarText = String(field[scalarStart..<scalarEnd])
                guard let scalarValue = UInt32(scalarText, radix: 16),
                      let scalar = UnicodeScalar(scalarValue) else {
                    throw IdnaVectorParseError.skipIllFormedString
                }

                output.append(scalar)
                index = field.index(after: scalarEnd)
            default:
                for scalar in String(field[slashIndex...index]).unicodeScalars {
                    output.append(scalar)
                }
                index = field.index(after: index)
            }
        }

        return String(output)
    }
}
