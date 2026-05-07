//
//  MinimalDNS+Labels.swift
//  Mailecule
//
//  Created by Jim Studt on 5/7/26.
//

extension String {
    var toLabels : [String] {
        let separatorScalars: Set<UnicodeScalar> = [
            ".",
            "\u{3002}", // ideographic full stop
            "\u{FF0E}", // fullwidth full stop
            "\u{FF61}"  // halfwidth ideographic full stop
        ]

        var normalizedScalars = String.UnicodeScalarView()
        for scalar in self.unicodeScalars {
            if separatorScalars.contains(scalar) {
                normalizedScalars.append(".")
            } else {
                normalizedScalars.append(scalar)
            }
        }
        let normalized = String(normalizedScalars)

        let labels = normalized.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
        
        return labels.map{ normalizeLabel($0)}
    }
}

fileprivate func normalizeLabel(_ label: String) -> String {
    return label
}
