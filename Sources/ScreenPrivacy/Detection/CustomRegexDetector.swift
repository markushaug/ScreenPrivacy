import Foundation

/// A user-defined regular expression rule stored per profile and synced to the browser extension.
struct CustomRegexRule: Codable, Identifiable, Equatable, Sendable {
    static let maxPatternLength = 256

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

    /// Validates syntax, length, and guards against catastrophic-backtracking (ReDoS) nested quantifiers.
    static func validate(_ pattern: String) -> String? {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Enter a regular expression pattern." }
        guard trimmed.count <= maxPatternLength else {
            return "Pattern must be \(maxPatternLength) characters or fewer."
        }
        if containsNestedQuantifier(trimmed) {
            return "Pattern contains nested quantifiers that could cause slow backtracking."
        }
        do {
            _ = try NSRegularExpression(pattern: trimmed)
            return nil
        } catch {
            return "Invalid regular expression syntax."
        }
    }

    /// Detects classic exponential-backtracking ReDoS constructs such as `(a+)+`, `(\w*)*`, `(a+){2,}`, `(.+)*`.
    static func containsNestedQuantifier(_ pattern: String) -> Bool {
        var groupHasQuantifier: [Bool] = []
        var escaped = false
        var inCharClass = false
        let chars = Array(pattern)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" {
                escaped = true
                i += 1
                continue
            }
            if inCharClass {
                if ch == "]" { inCharClass = false }
                i += 1
                continue
            }
            if ch == "[" {
                inCharClass = true
                i += 1
                continue
            }
            if ch == "(" {
                groupHasQuantifier.append(false)
                i += 1
                continue
            }
            if ch == ")" {
                let innerHadQuantifier = groupHasQuantifier.popLast() ?? false
                let nextIdx = i + 1
                let groupFollowedByUnboundedQuantifier: Bool
                if nextIdx < chars.count {
                    let next = chars[nextIdx]
                    if next == "+" || next == "*" {
                        groupFollowedByUnboundedQuantifier = true
                    } else if next == "{" {
                        // Look ahead for `{m,}` or `{m,n}` with n > 1
                        var j = nextIdx + 1
                        var spec = ""
                        while j < chars.count && chars[j] != "}" && spec.count < 16 {
                            spec.append(chars[j])
                            j += 1
                        }
                        if j < chars.count && chars[j] == "}" {
                            let parts = spec.split(separator: ",", omittingEmptySubsequences: false)
                            if parts.count == 2 {
                                let upper = Int(parts[1])
                                groupFollowedByUnboundedQuantifier = (parts[1].isEmpty || (upper ?? 2) > 1)
                            } else if parts.count == 1, let exact = Int(parts[0]) {
                                groupFollowedByUnboundedQuantifier = exact > 1
                            } else {
                                groupFollowedByUnboundedQuantifier = false
                            }
                        } else {
                            groupFollowedByUnboundedQuantifier = false
                        }
                    } else {
                        groupFollowedByUnboundedQuantifier = false
                    }
                } else {
                    groupFollowedByUnboundedQuantifier = false
                }

                if innerHadQuantifier && groupFollowedByUnboundedQuantifier {
                    return true
                }
                if (innerHadQuantifier || groupFollowedByUnboundedQuantifier), !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
                i += 1
                continue
            }
            if (ch == "+" || ch == "*" || ch == "{") && !groupHasQuantifier.isEmpty {
                groupHasQuantifier[groupHasQuantifier.count - 1] = true
            }
            i += 1
        }
        return false
    }
}

/// Runs user-defined regular expressions over scanned text elements safely off `@MainActor`.
/// Enforces pattern safety validation, text-length bounds, and zero-length match guards.
struct CustomRegexDetector: SensitiveDetector, @unchecked Sendable {
    private static let maxScanCharacters = 16_384

    let categories: Set<SensitiveCategory> = [.customRegex]
    private let compiled: [NSRegularExpression]

    init(rules: [CustomRegexRule]) {
        self.compiled = rules.compactMap { rule in
            guard rule.isEnabled else { return nil }
            let trimmed = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard CustomRegexRule.validate(trimmed) == nil else { return nil }
            let opts: NSRegularExpression.Options = rule.isCaseInsensitive ? [.caseInsensitive] : []
            return try? NSRegularExpression(pattern: trimmed, options: opts)
        }
    }

    func matches(in text: String, enabled: Set<SensitiveCategory>) -> [SensitiveMatch] {
        guard enabled.contains(.customRegex), !compiled.isEmpty, !text.isEmpty else { return [] }
        guard text.count <= Self.maxScanCharacters else { return [] }

        var out: [SensitiveMatch] = []
        let full = NSRange(text.startIndex..., in: text)

        for regex in compiled {
            regex.enumerateMatches(in: text, options: [], range: full) { result, _, stop in
                guard let result else { return }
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
