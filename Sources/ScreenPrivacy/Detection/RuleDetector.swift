import Foundation

/// Deterministic, offline detection of structured PII: emails, phones, URLs,
/// addresses, cards, IBANs, SSNs, IPv4 addresses, and secret/token strings.
struct RuleDetector: SensitiveDetector, @unchecked Sendable {
    let categories: Set<SensitiveCategory> = [
        .email, .phone, .url, .address, .creditCard, .iban, .currency, .ssn, .ipAddress, .secret
    ]

    private static let maxScanCharacters = 32_768

    private static let sharedDataDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType([.link, .phoneNumber, .address]).rawValue
    )

    private static let cardRegex = try? NSRegularExpression(
        pattern: #"\b(?:\d[ -]?){13,19}\b"#
    )
    private static let ibanRegex = try? NSRegularExpression(
        pattern: #"\b[A-Z]{2}\d{2}(?:[ ]?[A-Z0-9]{4}){2,7}(?:[ ]?[A-Z0-9]{1,4})?\b"#
    )
    private static let emailRegex = try? NSRegularExpression(
        pattern: #"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#,
        options: [.caseInsensitive]
    )
    private static let ssnRegex = try? NSRegularExpression(
        pattern: #"\b\d{3}-\d{2}-\d{4}\b"#
    )
    private static let awsKeyRegex = try? NSRegularExpression(
        pattern: #"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#
    )
    private static let bearerRegex = try? NSRegularExpression(
        pattern: #"\bBearer\s+[A-Za-z0-9\-._~+/]+=*"#,
        options: [.caseInsensitive]
    )
    private static let secretAssignRegex = try? NSRegularExpression(
        pattern: #"(?:password|passwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key)\s*[:=]\s*\S+"#,
        options: [.caseInsensitive]
    )
    // Modern developer API keys & tokens (OpenAI, Anthropic, GitHub, Slack, Google, Stripe, JWT).
    private static let apiTokenRegex = try? NSRegularExpression(
        pattern: #"\b(?:sk-(?:proj-|ant-|live-|test-)?[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z\-_]{35}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})\b"#
    )
    private static let ipv4Regex = try? NSRegularExpression(
        pattern: #"\b(?:(?:25[0-5]|2[0-4]\d|[01]?\d\d?)\.){3}(?:25[0-5]|2[0-4]\d|[01]?\d\d?)\b"#
    )
    // Financial amounts & balances: "$12,450.00", "-142,50 €", "€ -4.200,50", "+1.250,00 €", "CHF 3'400", "USD 24,000", "$42k"
    private static let currencyRegex = try? NSRegularExpression(
        pattern: #"(?:[-+−]\s?)?(?:(?:[$€£¥]|\b(?:CHF|USD|EUR|GBP))\s?(?:[-+−]\s?)?\d(?:[\d.,']*\d)?(?:\s?[kKmMbB]\b)?|\b\d(?:[\d.,']*\d)?(?:\s?[kKmMbB])?\s?(?:[$€£¥]|(?:CHF|USD|EUR|GBP)\b))"#
    )

    func matches(in text: String, enabled: Set<SensitiveCategory>) -> [SensitiveMatch] {
        guard !text.isEmpty, text.count <= Self.maxScanCharacters else { return [] }
        var results: [SensitiveMatch] = []
        let full = NSRange(text.startIndex..., in: text)

        // Reuse the cached NSDataDetector instead of compiling ICU regex tables on every element.
        let needsDataDetector = enabled.contains(.phone) || enabled.contains(.address)
            || enabled.contains(.url) || enabled.contains(.email)
        if needsDataDetector, let detector = Self.sharedDataDetector {
            detector.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
                guard let result else { return }
                let category: SensitiveCategory?
                switch result.resultType {
                case .phoneNumber: category = .phone
                case .address:     category = .address
                case .link:
                    if let url = result.url, url.scheme == "mailto" {
                        category = .email
                    } else {
                        category = .url
                    }
                default: category = nil
                }
                guard let cat = category, enabled.contains(cat),
                      let range = Range(result.range, in: text) else { return }
                results.append(SensitiveMatch(
                    category: cat,
                    range: range,
                    matchedText: String(text[range])
                ))
            }
        }

        if enabled.contains(.email) {
            results.append(contentsOf: regexMatches(Self.emailRegex, in: text, category: .email))
        }

        if enabled.contains(.creditCard), let regex = Self.cardRegex {
            regex.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
                guard let result, let range = Range(result.range, in: text) else { return }
                let candidate = String(text[range])
                let digits = candidate.filter(\.isNumber)
                guard digits.count >= 13, digits.count <= 19, Self.luhnValid(digits) else { return }
                results.append(SensitiveMatch(
                    category: .creditCard,
                    range: range,
                    matchedText: candidate
                ))
            }
        }

        if enabled.contains(.iban), let regex = Self.ibanRegex {
            regex.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
                guard let result, let range = Range(result.range, in: text) else { return }
                let candidate = String(text[range])
                let compact = candidate.filter { !$0.isWhitespace }
                guard compact.count >= 15, compact.count <= 34 else { return }
                results.append(SensitiveMatch(
                    category: .iban,
                    range: range,
                    matchedText: candidate
                ))
            }
        }

        if enabled.contains(.ssn) {
            results.append(contentsOf: regexMatches(Self.ssnRegex, in: text, category: .ssn))
        }
        if enabled.contains(.currency) {
            results.append(contentsOf: regexMatches(Self.currencyRegex, in: text, category: .currency))
        }
        if enabled.contains(.ipAddress) {
            results.append(contentsOf: ipv4Matches(in: text))
        }
        if enabled.contains(.secret) {
            results.append(contentsOf: regexMatches(Self.awsKeyRegex, in: text, category: .secret))
            results.append(contentsOf: regexMatches(Self.bearerRegex, in: text, category: .secret))
            results.append(contentsOf: regexMatches(Self.secretAssignRegex, in: text, category: .secret))
            results.append(contentsOf: regexMatches(Self.apiTokenRegex, in: text, category: .secret))
        }

        return results
    }

    private func regexMatches(
        _ regex: NSRegularExpression?,
        in text: String,
        category: SensitiveCategory
    ) -> [SensitiveMatch] {
        guard let regex else { return [] }
        var out: [SensitiveMatch] = []
        let full = NSRange(text.startIndex..., in: text)
        regex.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
            guard let result, let range = Range(result.range, in: text) else { return }
            out.append(SensitiveMatch(
                category: category,
                range: range,
                matchedText: String(text[range])
            ))
        }
        return out
    }

    private func ipv4Matches(in text: String) -> [SensitiveMatch] {
        guard let regex = Self.ipv4Regex else { return [] }
        var out: [SensitiveMatch] = []
        let full = NSRange(text.startIndex..., in: text)
        regex.enumerateMatches(in: text, options: [], range: full) { result, _, _ in
            guard let result, let range = Range(result.range, in: text) else { return }
            let candidate = String(text[range])
            let parts = candidate.split(separator: ".")
            guard parts.count == 4,
                  parts.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) else { return }
            out.append(SensitiveMatch(
                category: .ipAddress,
                range: range,
                matchedText: candidate
            ))
        }
        return out
    }

    /// Luhn checksum validation to avoid flagging arbitrary long digit runs.
    static func luhnValid(_ digits: String) -> Bool {
        var sum = 0
        var alternate = false
        for char in digits.reversed() {
            guard let d = char.wholeNumberValue else { return false }
            var value = d
            if alternate {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
            alternate.toggle()
        }
        return sum % 10 == 0
    }
}
