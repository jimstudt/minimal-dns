import Foundation

enum IdnaMappingAction: Sendable, Equatable {
    case valid
    case mapped([UInt8])
    case deviation([UInt8])
    case ignored
    case disallowed
}

struct IdnaMappingTableEntry: Sendable, Equatable {
    let range: ClosedRange<UInt32>
    let action: IdnaMappingAction
    let isNV8: Bool
    let isXV8: Bool
}

enum IdnaMappingTableError: Error, Equatable {
    case invalidCharacter(UnicodeScalar)
    case illegalHyphenation(String)
    case acePrefix(String)
}

func processIDNA( unicode: String, checkHyphens : Bool = true) throws -> String {
    return try toIdnaLabels(unicode: unicode, checkHyphens: checkHyphens).joined(separator: ".")
}

func toIdnaLabels( unicode: String, checkHyphens : Bool = true) throws -> [String] {

    let mapped = try mapIDNA(unicode)
    let normalized = mapped.precomposedStringWithCanonicalMapping
    let labels = normalized.split(separator: ".")
    let idnaConformed = try labels.map{ label throws -> String in
        let label = String(label)

        // Do 4.1 validaty checks
        
        // 1. NFC normalization, we did that above.
        
        if checkHyphens {
            // 2. no "--" in positions 3 and 4
            if label.count >= 4 {
                let thirdIndex = label.index(label.startIndex, offsetBy: 2)
                let fourthIndex = label.index(after: thirdIndex)
               if label[thirdIndex] == "-", label[fourthIndex] == "-" {
                    throw IdnaMappingTableError.illegalHyphenation(label)
                }
            }

            // 3. Not start or end with "-"
            if label.first == "-" || label.last == "-" {
                throw IdnaMappingTableError.illegalHyphenation(label)
            }
        } else if label.hasPrefix("xn--") {
            // 4. Not begin "xn--"
            throw IdnaMappingTableError.acePrefix(label)
        }
        // 5. Not contain ".", we jsut split() on that so, the labels don't.
        
        // 6. Not start with a combining mark
        // TBD
        
        // 7. IDNA mapping table, honestly that's still confusing, but we cuaght a lot of it in mapIDNA.
        // TBD
        
        // 8. CheckJoiners
        // TBD
        
        // 9. CheckBidi
        // TBD
        
        if label.contains(where: { !$0.isASCII }) {
            // If any non-ascii, then punycode and xn--.
            return "xn--" + punycode( unicode: label)
        } else {
            return label
        }
    }
    
    return idnaConformed
}

fileprivate func punycode( unicode: String) -> String {
    let scalars = unicode.unicodeScalars.map(\.value)

    let base: UInt32 = 36
    let tMin: UInt32 = 1
    let tMax: UInt32 = 26
    let skew: UInt32 = 38
    let damp: UInt32 = 700
    let initialBias: UInt32 = 72
    let initialN: UInt32 = 128
    let delimiter: Character = "-"

    func encodeDigit(_ digit: UInt32) -> Character {
        let value: UInt32
        if digit < 26 {
            value = digit + 97
        } else {
            value = digit - 26 + 48
        }
        return Character(UnicodeScalar(value)!)
    }

    func adapt(delta: UInt32, numPoints: UInt32, isFirstTime: Bool) -> UInt32 {
        var delta = isFirstTime ? delta / damp : delta / 2
        delta += delta / numPoints

        var k: UInt32 = 0
        while delta > ((base - tMin) * tMax) / 2 {
            delta /= base - tMin
            k += base
        }

        return k + (((base - tMin + 1) * delta) / (delta + skew))
    }

    var output = String(scalars.compactMap { scalar in
        guard scalar < 0x80 else { return nil }
        return Character(UnicodeScalar(scalar)!)
    })

    let basicCount = UInt32(output.unicodeScalars.count)
    var handledCount = basicCount

    if basicCount > 0 && handledCount < UInt32(scalars.count) {
        output.append(delimiter)
    }

    var n = initialN
    var delta: UInt32 = 0
    var bias = initialBias

    while handledCount < UInt32(scalars.count) {
        guard let nextCodePoint = scalars.filter({ $0 >= n }).min() else {
            break
        }

        delta += (nextCodePoint - n) * (handledCount + 1)
        n = nextCodePoint

        for scalar in scalars {
            if scalar < n {
                delta += 1
            }

            guard scalar == n else {
                continue
            }

            var q = delta
            var k = base

            while true {
                let t: UInt32
                if k <= bias {
                    t = tMin
                } else if k >= bias + tMax {
                    t = tMax
                } else {
                    t = k - bias
                }

                if q < t {
                    break
                }

                output.append(encodeDigit(t + ((q - t) % (base - t))))
                q = (q - t) / (base - t)
                k += base
            }

            output.append(encodeDigit(q))
            bias = adapt(delta: delta, numPoints: handledCount + 1, isFirstTime: handledCount == basicCount)
            delta = 0
            handledCount += 1
        }

        delta += 1
        n += 1
    }

    return output
}

func mapIDNA(_ input: String) throws -> String {
    var normalizedScalars = String.UnicodeScalarView()

    for scalar in input.unicodeScalars {
        let entry = try idnaMappingEntry(for: scalar)

        switch entry.action {
        case .valid:
            normalizedScalars.append(scalar)
        case .mapped(let bytes), .deviation(let bytes):
            normalizedScalars.append(contentsOf: String(decoding: bytes, as: UTF8.self).unicodeScalars)
        case .ignored:
            continue
        case .disallowed:
            throw IdnaMappingTableError.invalidCharacter(scalar)
        }
    }

    return String(normalizedScalars)
}

private func idnaMappingEntry(for scalar: UnicodeScalar) throws -> IdnaMappingTableEntry {
    let chunkIndex = Int(scalar.value / 0x400)

    guard chunkIndex >= 0, chunkIndex < IdnaMappingTable.count else {
        throw IdnaMappingTableError.invalidCharacter(scalar)
    }
    let chunk = IdnaMappingTable[chunkIndex]

    guard !chunk.isEmpty else {
        throw IdnaMappingTableError.invalidCharacter(scalar)
    }

    var low = 0
    var high = chunk.count - 1

    while low <= high {
        let mid = low + (high - low) / 2
        let entry = chunk[mid]

        if scalar.value < entry.range.lowerBound {
            high = mid - 1
            continue
        }

        if scalar.value > entry.range.upperBound {
            low = mid + 1
            continue
        }

        return entry
    }

    throw IdnaMappingTableError.invalidCharacter(scalar)
}
