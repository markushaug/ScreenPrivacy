import Foundation
import CoreGraphics
import ApplicationServices

/// Runs all detectors over scanned elements (fully off `@MainActor`) and produces
/// blur regions in global Cocoa screen coordinates.
///
/// Highlights:
/// 1. Glyph-accurate sub-rect mapping (Vision OCR substring boxes -> AXBoundsForRange -> proportional fallback).
/// 2. Generalized same-row OCR fragment joining so multi-word names ("Alex" + "Rivera"),
///    emails, IBANs, and credit cards split across adjacent Vision observations are still caught.
/// 3. Smart overlap/containment merging so duplicate matches collapse into one crisp patch.
struct DetectionPipeline: Sendable {
    private let detectors: [any SensitiveDetector]
    let enabledCategories: Set<SensitiveCategory>
    let userTerms: [String]
    let customRegexes: [CustomRegexRule]
    let matchInsideWords: Bool

    init(
        userTerms: [String],
        enabledCategories: Set<SensitiveCategory>,
        customRegexes: [CustomRegexRule] = [],
        matchInsideWords: Bool = true
    ) {
        self.userTerms = userTerms
        self.customRegexes = customRegexes
        let hasActiveCustomRegex = customRegexes.contains { $0.isEnabled && !$0.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        self.enabledCategories = hasActiveCustomRegex ? enabledCategories.union([.customRegex]) : enabledCategories
        self.matchInsideWords = matchInsideWords
        self.detectors = [
            RuleDetector(),
            UserTermDetector(terms: userTerms, matchInsideWords: matchInsideWords),
            CustomRegexDetector(rules: customRegexes),
            NERDetector()
        ]
    }

    func regions(for elements: [ScreenElement], extra: [BlurRegion] = []) -> [BlurRegion] {
        var regions: [BlurRegion] = extra
        let primaryHeight = CoordinateSpace.primaryScreenHeight()

        for element in elements {
            let matches = detect(in: element.text)
            for match in matches {
                if let rect = subRect(for: match.range, in: element, primaryHeight: primaryHeight) {
                    regions.append(BlurRegion(
                        frame: rect,
                        category: match.category,
                        source: element.source,
                        windowID: element.windowID,
                        displayID: element.displayID
                    ))
                }
            }
        }

        // Vision often splits multi-word names, emails, IBANs, and card numbers
        // across adjacent horizontal boxes on the same line. Join neighbors and re-check.
        regions.append(contentsOf: splitRowRegions(in: elements, primaryHeight: primaryHeight))

        return mergeOverlapping(regions)
    }

    private func detect(in text: String) -> [SensitiveMatch] {
        var all: [SensitiveMatch] = []
        for detector in detectors {
            guard !detector.categories.isDisjoint(with: enabledCategories) else { continue }
            all.append(contentsOf: detector.matches(in: text, enabled: enabledCategories))
        }
        return all
    }

    /// Map a character range to a global Cocoa sub-rect within the element's frame.
    private func subRect(
        for range: Range<String.Index>,
        in element: ScreenElement,
        primaryHeight: CGFloat
    ) -> CGRect? {
        let text = element.text
        let frame = element.frame

        // 1. Vision OCR glyph-accurate bounding box (allow up to 420pt for zoomed images/headlines).
        if let exact = element.boundsForRange?(range),
           exact.width > 2, exact.height > 2, exact.height < 420 {
            return exact.insetBy(dx: -3, dy: -2)
        }

        // 2. AXBoundsForRangeParameterizedAttribute for exact character bounds.
        if let axEl = element.axElement {
            let nsRange = NSRange(range, in: text)
            var cfRange = CFRange(location: nsRange.location, length: nsRange.length)
            if let axRange = AXValueCreate(.cfRange, &cfRange) {
                var boundsRef: CFTypeRef?
                let err = AXUIElementCopyParameterizedAttributeValue(
                    axEl,
                    kAXBoundsForRangeParameterizedAttribute as CFString,
                    axRange,
                    &boundsRef
                )
                if err == .success, let bVal = boundsRef, CFGetTypeID(bVal) == AXValueGetTypeID() {
                    var quartzRect = CGRect.zero
                    AXValueGetValue(bVal as! AXValue, .cgRect, &quartzRect)
                    if quartzRect.width > 2 && quartzRect.height > 2 && quartzRect.height < 420 {
                        let cocoaRect = CoordinateSpace.quartzToCocoa(quartzRect, primaryHeight: primaryHeight)
                        return cocoaRect.insetBy(dx: -3, dy: -2)
                    }
                }
            }
        }

        // 3. Fallback: proportional interpolation for single-line elements only.
        if frame.height > 64 || text.contains("\n") {
            return nil
        }

        let total = text.distance(from: text.startIndex, to: text.endIndex)
        guard total > 0 else { return nil }

        let startOffset = text.distance(from: text.startIndex, to: range.lowerBound)
        let endOffset = text.distance(from: text.startIndex, to: range.upperBound)

        let startFrac = CGFloat(startOffset) / CGFloat(total)
        let endFrac = CGFloat(endOffset) / CGFloat(total)

        let x = frame.origin.x + startFrac * frame.width
        let width = max(10, (endFrac - startFrac) * frame.width)
        let height = min(frame.height, 44)

        return CGRect(
            x: x - 3,
            y: frame.origin.y - 2,
            width: width + 6,
            height: height + 4
        )
    }

    // MARK: - Same-row OCR fragment joining

    private func splitRowRegions(in elements: [ScreenElement], primaryHeight: CGFloat) -> [BlurRegion] {
        let indices = elements.indices.filter { elements[$0].source == .ocr }
        guard indices.count >= 2 else { return [] }

        var rows: [[Int]] = []
        for i in indices {
            if let row = rows.firstIndex(where: {
                elements[$0[0]].displayID == elements[i].displayID &&
                sameRow(elements[$0[0]].frame, elements[i].frame)
            }) {
                rows[row].append(i)
            } else {
                rows.append([i])
            }
        }

        // Categories worth joining across horizontally split OCR observations.
        let joinableCategories: Set<SensitiveCategory> = enabledCategories.intersection([
            .userTerm, .customRegex, .creditCard, .iban, .currency, .email, .phone, .ssn, .secret
        ])
        guard !joinableCategories.isEmpty else { return [] }

        let rowDetectors: [any SensitiveDetector] = [
            RuleDetector(),
            UserTermDetector(terms: userTerms, matchInsideWords: matchInsideWords),
            CustomRegexDetector(rules: customRegexes)
        ]

        var regions: [BlurRegion] = []
        for row in rows {
            let ordered = row.sorted { elements[$0].frame.minX < elements[$1].frame.minX }
            var run: [Int] = []
            for i in ordered {
                if let previous = run.last {
                    let left = elements[previous].frame
                    let right = elements[i].frame
                    if right.minX - left.maxX > max(left.height, right.height) * 2.2 {
                        regions.append(contentsOf: inspectRun(
                            run, in: elements, detectors: rowDetectors,
                            categories: joinableCategories, primaryHeight: primaryHeight
                        ))
                        run.removeAll(keepingCapacity: true)
                    }
                }
                run.append(i)
            }
            regions.append(contentsOf: inspectRun(
                run, in: elements, detectors: rowDetectors,
                categories: joinableCategories, primaryHeight: primaryHeight
            ))
        }
        return regions
    }

    private func inspectRun(
        _ run: [Int],
        in elements: [ScreenElement],
        detectors: [any SensitiveDetector],
        categories: Set<SensitiveCategory>,
        primaryHeight: CGFloat
    ) -> [BlurRegion] {
        guard run.count >= 2 else { return [] }
        var joined = ""
        var spans: [(index: Int, range: NSRange)] = []
        for i in run {
            if !joined.isEmpty { joined += " " }
            spans.append((i, NSRange(location: joined.utf16.count, length: elements[i].text.utf16.count)))
            joined += elements[i].text
        }

        var hits: [SensitiveMatch] = []
        for detector in detectors {
            guard !detector.categories.isDisjoint(with: categories) else { continue }
            hits.append(contentsOf: detector.matches(in: joined, enabled: categories))
        }
        guard !hits.isEmpty else { return [] }

        var regions: [BlurRegion] = []
        for hit in hits {
            let nsRange = NSRange(hit.range, in: joined)
            // Only emit from the row-join pass if the match actually spans >= 2 observations.
            let touchedSpans = spans.filter { NSIntersectionRange(nsRange, $0.range).length > 0 }
            guard touchedSpans.count >= 2 else { continue }

            var unionRect = CGRect.null
            var displayID = elements[touchedSpans[0].index].displayID
            for span in touchedSpans {
                let overlap = NSIntersectionRange(nsRange, span.range)
                let localNS = NSRange(location: overlap.location - span.range.location, length: overlap.length)
                let rect: CGRect
                if let local = Range(localNS, in: elements[span.index].text),
                   let exact = subRect(for: local, in: elements[span.index], primaryHeight: primaryHeight) {
                    rect = exact
                } else {
                    rect = elements[span.index].frame.insetBy(dx: -3, dy: -2)
                }
                unionRect = unionRect.isNull ? rect : unionRect.union(rect)
                displayID = elements[span.index].displayID
            }
            if !unionRect.isNull && unionRect.height < 420 {
                regions.append(BlurRegion(
                    frame: unionRect,
                    category: hit.category,
                    source: .ocr,
                    windowID: nil,
                    displayID: displayID
                ))
            }
        }
        return regions
    }

    private func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
        min(a.maxY, b.maxY) - max(a.minY, b.minY) >= min(a.height, b.height) * 0.55 &&
        max(a.height, b.height) <= min(a.height, b.height) * 2.2
    }

    /// Transitive merge of overlapping or closely adjacent same-line text boxes on the same window/display
    /// so neighboring hits like `[Alex]` + `[Rivera]` fuse into one smooth continuous pill.
    private func mergeOverlapping(_ regions: [BlurRegion]) -> [BlurRegion] {
        guard regions.count >= 2 else { return regions }

        var out = regions
        var mergedAny = true
        while mergedAny {
            mergedAny = false
            var next: [BlurRegion] = []
            next.reserveCapacity(out.count)

            for region in out {
                if let idx = next.firstIndex(where: { existing in
                    guard existing.windowID == region.windowID && existing.displayID == region.displayID else {
                        return false
                    }
                    if existing.category.isVisualBlock || region.category.isVisualBlock {
                        return existing.category == region.category &&
                            BoxMerger.shouldMergeVisualRects(existing.frame, region.frame)
                    }
                    return BoxMerger.shouldMergeTextRects(existing.frame, region.frame)
                }) {
                    let merged = next[idx].frame.union(region.frame)
                    let winnerCategory = categoryPriority(region.category) > categoryPriority(next[idx].category)
                        ? region.category
                        : next[idx].category
                    next[idx] = BlurRegion(
                        frame: merged,
                        category: winnerCategory,
                        source: next[idx].source,
                        windowID: next[idx].windowID,
                        displayID: next[idx].displayID
                    )
                    mergedAny = true
                } else {
                    next.append(region)
                }
            }
            out = next
        }
        return out
    }

    private func categoryPriority(_ category: SensitiveCategory) -> Int {
        switch category {
        case .customArea: return 110
        case .browserAddressBar: return 105
        case .userTerm: return 100
        case .customRegex: return 98
        case .secret: return 95
        case .creditCard: return 90
        case .iban: return 88
        case .currency: return 86
        case .ssn: return 85
        case .email: return 80
        case .qrCode: return 75
        case .phone: return 70
        case .address: return 65
        case .ipAddress: return 60
        case .personName: return 55
        case .organization: return 50
        case .place: return 45
        case .face: return 40
        case .url: return 30
        }
    }
}
