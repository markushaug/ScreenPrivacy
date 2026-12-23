import Foundation

/// Matches user-supplied personal terms (names, aliases, emails, IDs, handles)
/// case- and diacritic-insensitively.
///
/// Features:
/// 1. Substring matching inside handles, domains & paths for terms >= 4 chars
///    (e.g. "alex" catches "alexrivera.example.com", "/Users/alex", "AlexRivera").
/// 2. OCR phantom-space tolerance for terms >= 5 chars: if fast OCR splits
///    "alex@example.com" into "alex@example. com" or "ACC6524JG4" into "ACC 6524JG4",
///    maps the whitespace-collapsed hit right back to the exact original character range.
struct UserTermDetector: SensitiveDetector, Sendable {
    let categories: Set<SensitiveCategory> = [.userTerm]

    private let terms: [String]
    private let compactTerms: [(original: String, compact: String)]
    private let matchInsideWords: Bool

    init(terms: [String], matchInsideWords: Bool = true) {
        self.matchInsideWords = matchInsideWords
        let normalized = terms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        self.terms = normalized
        self.compactTerms = normalized.compactMap { term in
            let compact = term.filter { !$0.isWhitespace }
            guard compact.count >= 5 else { return nil }
            return (term, compact)
        }
    }

    func matches(in text: String, enabled: Set<SensitiveCategory>) -> [SensitiveMatch] {
        guard enabled.contains(.userTerm), !terms.isEmpty else { return [] }
        var results: [SensitiveMatch] = []

        // Pass 1: Direct case- & diacritic-insensitive search.
        for term in terms {
            let allowSubstring = matchInsideWords && term.count >= 4
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(of: term,
                                         options: [.caseInsensitive, .diacriticInsensitive],
                                         range: searchStart..<text.endIndex) {
                if allowSubstring || isWholeWord(found, in: text) {
                    results.append(SensitiveMatch(
                        category: .userTerm,
                        range: found,
                        matchedText: String(text[found])
                    ))
                }
                searchStart = found.upperBound
            }
        }

        // Pass 2: Whitespace-collapsed search for OCR phantom spaces (e.g. "alex. rivera@example. com").
        if !compactTerms.isEmpty && text.contains(where: \.isWhitespace) {
            var compactChars: [Character] = []
            var origIndices: [String.Index] = []
            compactChars.reserveCapacity(text.count)
            origIndices.reserveCapacity(text.count)

            var idx = text.startIndex
            while idx < text.endIndex {
                let ch = text[idx]
                if !ch.isWhitespace {
                    compactChars.append(ch)
                    origIndices.append(idx)
                }
                idx = text.index(after: idx)
            }

            let compactText = String(compactChars)
            for item in compactTerms {
                var searchStart = compactText.startIndex
                while searchStart < compactText.endIndex,
                      let found = compactText.range(of: item.compact,
                                                    options: [.caseInsensitive, .diacriticInsensitive],
                                                    range: searchStart..<compactText.endIndex) {
                    let startOffset = compactText.distance(from: compactText.startIndex, to: found.lowerBound)
                    let endOffset = compactText.distance(from: compactText.startIndex, to: found.upperBound) - 1
                    if startOffset >= 0 && endOffset >= startOffset && endOffset < origIndices.count {
                        let origLower = origIndices[startOffset]
                        let origUpper = text.index(after: origIndices[endOffset])
                        let origRange = origLower..<origUpper
                        // Only add if this span spans <= 4 extra whitespace chars (prevents wild cross-sentence matches)
                        let spanLen = text.distance(from: origLower, to: origUpper)
                        if spanLen <= item.compact.count + 4 {
                            let alreadyCovered = results.contains {
                                $0.range.lowerBound <= origRange.lowerBound && $0.range.upperBound >= origRange.upperBound
                            }
                            if !alreadyCovered && (matchInsideWords || isWholeWord(origRange, in: text)) {
                                results.append(SensitiveMatch(
                                    category: .userTerm,
                                    range: origRange,
                                    matchedText: String(text[origRange])
                                ))
                            }
                        }
                    }
                    searchStart = found.upperBound
                }
            }
        }

        return results
    }

    private func isWholeWord(_ range: Range<String.Index>, in text: String) -> Bool {
        let before: Character? = range.lowerBound > text.startIndex
            ? text[text.index(before: range.lowerBound)] : nil
        let after: Character? = range.upperBound < text.endIndex
            ? text[range.upperBound] : nil
        let boundary: (Character?) -> Bool = { ch in
            guard let ch else { return true }
            return !(ch.isLetter || ch.isNumber)
        }
        return boundary(before) && boundary(after)
    }
}
