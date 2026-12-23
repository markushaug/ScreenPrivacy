import Foundation

/// A user-defined regular expression rule stored per profile and synced to the browser extension.
struct CustomRegexRule: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var pattern: String
    var isCaseInsensitive: Bool
    var isEnabled: Bool

    init(
        id: UUID = UUID(),
        name: String = "",
        pattern: String,
        isCaseInsensitive: Bool = true,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.isCaseInsensitive = isCaseInsensitive
        self.isEnabled = isEnabled
    }

    var displayLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? pattern : trimmed
    }

    /// Validates whether `pattern` compiles cleanly as an `NSRegularExpression`.
    static func validate(_ pattern: String) -> String? {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter a regular expression pattern." }
        do {
            _ = try NSRegularExpression(pattern: trimmed)
            return nil
        } catch {
            return "Invalid regular expression syntax."
        }
    }
}

/// Runs user-defined regular expressions over scanned text elements safely off `@MainActor`.
/// Guards against zero-length matches (like `^` or `.*`) so arbitrary user regexes can never stall or loop.
struct CustomRegexDetector: SensitiveDetector, @unchecked Sendable {
    let categories: Set<SensitiveCategory> = [.customRegex]
    private let compiled: [NSRegularExpression]

    init(rules: [CustomRegexRule]) {
        self.compiled = rules.compactMap { rule in
            guard rule.isEnabled else { return nil }
            let trimmed = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let opts: NSRegularExpression.Options = rule.isCaseInsensitive ? [.caseInsensitive] : []
            return try? NSRegularExpression(pattern: trimmed, options: opts)
        }
    }

    func matches(in text: String, enabled: Set<SensitiveCategory>) -> [SensitiveMatch] {
        guard enabled.contains(.customRegex), !compiled.isEmpty, !text.isEmpty else { return [] }
        var out: [SensitiveMatch] = []
        let full = NSRange(text.startIndex..., in: text)

        for regex in compiled {
            regex.enumerateMatches(in: text, options: [], range: full) { result, _, stop in
                guard let result else { return }
                // Ignore empty 0-length matches so patterns like `a*` never emit hundreds of empty boxes.
                guard result.range.length > 0,
                      let range = Range(result.range, in: text) else { return }
                out.append(SensitiveMatch(
                    category: .customRegex,
                    range: range,
                    matchedText: String(text[range])
                ))
                if out.count >= 120 {
                    stop.pointee = true
                }
            }
        }
        return out
    }
}
