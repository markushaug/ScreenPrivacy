import Foundation
import NaturalLanguage

/// On-device named-entity recognition using Apple's NaturalLanguage framework.
/// Catches person names, places, and organizations that weren't explicitly
/// listed as user terms. Fully offline; no network, no external model files.
struct NERDetector: SensitiveDetector, Sendable {
    let categories: Set<SensitiveCategory> = [.personName, .place, .organization]

    func matches(in text: String, enabled: Set<SensitiveCategory>) -> [SensitiveMatch] {
        let active = categories.intersection(enabled)
        guard !active.isEmpty else { return [] }
        guard text.count >= 3 else { return [] }

        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text

        var results: [SensitiveMatch] = []
        let options: NLTagger.Options = [.omitPunctuation, .omitWhitespace, .joinNames]

        tagger.enumerateTags(in: text.startIndex..<text.endIndex,
                             unit: .word,
                             scheme: .nameType,
                             options: options) { tag, range in
            guard let tag else { return true }
            let category: SensitiveCategory?
            switch tag {
            case .personalName:     category = .personName
            case .placeName:        category = .place
            case .organizationName: category = .organization
            default:                category = nil
            }
            if let cat = category, active.contains(cat) {
                results.append(SensitiveMatch(
                    category: cat,
                    range: range,
                    matchedText: String(text[range])
                ))
            }
            return true
        }
        return results
    }
}
