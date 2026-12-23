import Foundation

/// A detector finds sensitive spans within a piece of text.
/// Detectors are cheap-first: rules, then user terms, then ML.
protocol SensitiveDetector: Sendable {
    /// Which categories this detector can produce (used for enable/disable).
    var categories: Set<SensitiveCategory> { get }

    /// Find sensitive matches in `text`. `enabled` filters which categories
    /// are currently active; a detector should skip disabled categories.
    func matches(in text: String, enabled: Set<SensitiveCategory>) -> [SensitiveMatch]
}
