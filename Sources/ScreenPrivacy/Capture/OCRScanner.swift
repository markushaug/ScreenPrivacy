import CoreGraphics
import CoreVideo
import Foundation
import Vision

private struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Recognition speed/accuracy tier for adaptive Vision OCR.
enum OCRMode: Sendable {
    /// ~10–17ms on Apple Silicon ANE at native Retina 2.0x. Ideal during live scrolling & motion.
    case fast
    /// ~45–70ms on Apple Silicon ANE. Catches tiny dark-mode monospace terminal fonts, stylized images & photos.
    case accurate
}

/// Output of one Vision OCR + optional face & QR/barcode pass over a display (or ROI within a display).
struct DisplayOCRResult: Sendable {
    let displayID: CGDirectDisplayID
    /// Global Cocoa screen rect that was scanned (either full display or dirty ROI).
    let scannedCocoaRect: CGRect
    let isFullDisplay: Bool
    let mode: OCRMode
    let regions: [BlurRegion]
    let faceRegions: [BlurRegion]
    let barcodeRegions: [BlurRegion]
    let durationMs: Double
}

/// High-speed on-device Vision OCR & face scanner operating directly on live native-Retina
/// `SCStream` `CVPixelBuffer`s.
///
/// Key optimizations:
/// - `minimumTextHeight = 0.005` so small 9–12pt dark-mode Terminal & dense web fonts are NEVER skipped!
/// - ROI-aware scanning: when only part of a display changed, scans just that region in ~8–15ms.
/// - Dual-speed: `.fast` during rapid scrolling, `.accurate` on small ROIs / settled frames.
/// - `customWords`: injects personal terms directly into Vision's decoder.
final class OCRScanner: Sendable {
    private static let recognitionLanguages: [String] = {
        let probe = VNRecognizeTextRequest()
        probe.recognitionLevel = .accurate
        let supported = (try? probe.supportedRecognitionLanguages()) ?? ["en-US", "de-DE"]

        var chosen: [String] = []
        for pref in Locale.preferredLanguages {
            let prefix = pref.split(separator: "-").first.map(String.init)?.lowercased() ?? ""
            if let exact = supported.first(where: { $0.caseInsensitiveCompare(pref) == .orderedSame }),
               !chosen.contains(exact) {
                chosen.append(exact)
            } else if !prefix.isEmpty,
                      let byLang = supported.first(where: { $0.lowercased().hasPrefix(prefix + "-") }),
                      !chosen.contains(byLang) {
                chosen.append(byLang)
            }
            if chosen.count >= 3 { break }
        }
        if !chosen.contains("en-US") { chosen.insert("en-US", at: 0) }
        return Array(chosen.prefix(3))
    }()

    func scan(
        pixelBuffer: CVPixelBuffer,
        displayID: CGDirectDisplayID,
        displayCocoaFrame: CGRect,
        roi: CGRect,
        mode: OCRMode,
        pipeline: DetectionPipeline,
        detectText: Bool = true,
        detectFaces: Bool,
        detectBarcodes: Bool = false
    ) -> DisplayOCRResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let clampedROI = clampROI(roi)
        let isFull = clampedROI.width >= 0.96 && clampedROI.height >= 0.96
        let scannedCocoaRect = CoordinateSpace.visionToCocoa(
            normalized: clampedROI,
            displayCocoaFrame: displayCocoaFrame
        )

        var requests: [VNRequest] = []
        let textRequest = makeTextRequest(roi: clampedROI, mode: mode, userTerms: pipeline.userTerms)
        if detectText {
            requests.append(textRequest)
        }

        let faceRequest = VNDetectFaceRectanglesRequest()
        if detectFaces {
            faceRequest.regionOfInterest = clampedROI
            requests.append(faceRequest)
        }

        let barcodeRequest = VNDetectBarcodesRequest()
        if detectBarcodes {
            barcodeRequest.regionOfInterest = clampedROI
            requests.append(barcodeRequest)
        }

        guard !requests.isEmpty else {
            return DisplayOCRResult(
                displayID: displayID,
                scannedCocoaRect: scannedCocoaRect,
                isFullDisplay: isFull,
                mode: mode,
                regions: [],
                faceRegions: [],
                barcodeRegions: [],
                durationMs: 0
            )
        }

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        do {
            try handler.perform(requests)
        } catch {
            return DisplayOCRResult(
                displayID: displayID,
                scannedCocoaRect: scannedCocoaRect,
                isFullDisplay: isFull,
                mode: mode,
                regions: [],
                faceRegions: [],
                barcodeRegions: [],
                durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
            )
        }

        let textRegions: [BlurRegion]
        if detectText {
            let elements = extractElements(
                from: textRequest.results ?? [],
                clampedROI: clampedROI,
                displayID: displayID,
                displayCocoaFrame: displayCocoaFrame
            )
            textRegions = pipeline.regions(for: elements)
        } else {
            textRegions = []
        }

        let faceRegions: [BlurRegion]
        if detectFaces {
            faceRegions = (faceRequest.results ?? []).compactMap { obs -> BlurRegion? in
                let fullNorm = CoordinateSpace.roiToFullNormalized(obs.boundingBox, roi: clampedROI)
                let rect = CoordinateSpace.visionToCocoa(
                    normalized: fullNorm,
                    displayCocoaFrame: displayCocoaFrame
                )
                guard rect.width > 12, rect.height > 12 else { return nil }
                return BlurRegion(
                    frame: rect.insetBy(dx: -6, dy: -6),
                    category: .face,
                    source: .ocr,
                    windowID: nil,
                    displayID: displayID
                )
            }
        } else {
            faceRegions = []
        }

        let barcodeRegions: [BlurRegion]
        if detectBarcodes {
            barcodeRegions = (barcodeRequest.results ?? []).compactMap { obs -> BlurRegion? in
                let fullNorm = CoordinateSpace.roiToFullNormalized(obs.boundingBox, roi: clampedROI)
                let rect = CoordinateSpace.visionToCocoa(
                    normalized: fullNorm,
                    displayCocoaFrame: displayCocoaFrame
                )
                guard rect.width > 10, rect.height > 10 else { return nil }
                return BlurRegion(
                    frame: rect.insetBy(dx: -5, dy: -5),
                    category: .qrCode,
                    source: .ocr,
                    windowID: nil,
                    displayID: displayID
                )
            }
        } else {
            barcodeRegions = []
        }

        return DisplayOCRResult(
            displayID: displayID,
            scannedCocoaRect: scannedCocoaRect,
            isFullDisplay: isFull,
            mode: mode,
            regions: textRegions,
            faceRegions: faceRegions,
            barcodeRegions: barcodeRegions,
            durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
        )
    }

    func scan(
        cgImage: CGImage,
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        displayCocoaFrame: CGRect,
        roi: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        mode: OCRMode = .accurate,
        pipeline: DetectionPipeline,
        detectFaces: Bool = false
    ) -> DisplayOCRResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let clampedROI = clampROI(roi)
        let isFull = clampedROI.width >= 0.96 && clampedROI.height >= 0.96
        let scannedCocoaRect = CoordinateSpace.visionToCocoa(
            normalized: clampedROI,
            displayCocoaFrame: displayCocoaFrame
        )

        let textRequest = makeTextRequest(roi: clampedROI, mode: mode, userTerms: pipeline.userTerms)
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([textRequest])
        } catch {
            return DisplayOCRResult(
                displayID: displayID,
                scannedCocoaRect: scannedCocoaRect,
                isFullDisplay: isFull,
                mode: mode,
                regions: [],
                faceRegions: [],
                barcodeRegions: [],
                durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
            )
        }

        let elements = extractElements(
            from: textRequest.results ?? [],
            clampedROI: clampedROI,
            displayID: displayID,
            displayCocoaFrame: displayCocoaFrame
        )

        return DisplayOCRResult(
            displayID: displayID,
            scannedCocoaRect: scannedCocoaRect,
            isFullDisplay: isFull,
            mode: mode,
            regions: pipeline.regions(for: elements),
            faceRegions: [],
            barcodeRegions: [],
            durationMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000
        )
    }

    private func makeTextRequest(roi: CGRect, mode: OCRMode, userTerms: [String]) -> VNRecognizeTextRequest {
        let req = VNRecognizeTextRequest()
        req.regionOfInterest = roi
        req.automaticallyDetectsLanguage = false
        req.usesLanguageCorrection = false
        // Critical for 9–12pt dark-mode Terminal & dense browser text!
        // Relative to ROI height (0.005 catches ~10px text on 2000px Retina!).
        req.minimumTextHeight = 0.005

        switch mode {
        case .fast:
            req.recognitionLevel = .fast
            req.recognitionLanguages = Array(Self.recognitionLanguages.prefix(2))
        case .accurate:
            req.recognitionLevel = .accurate
            req.recognitionLanguages = Self.recognitionLanguages
        }

        let customWords = buildCustomWords(from: userTerms)
        if !customWords.isEmpty {
            req.customWords = customWords
        }
        return req
    }

    private func extractElements(
        from observations: [VNRecognizedTextObservation],
        clampedROI: CGRect,
        displayID: CGDirectDisplayID,
        displayCocoaFrame: CGRect
    ) -> [ScreenElement] {
        var elements: [ScreenElement] = []
        elements.reserveCapacity(observations.count)

        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            let rawString = candidate.string
            guard !rawString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let fullNormBox = CoordinateSpace.roiToFullNormalized(obs.boundingBox, roi: clampedROI)
            let lineBox = CoordinateSpace.visionToCocoa(
                normalized: fullNormBox,
                displayCocoaFrame: displayCocoaFrame
            )
            guard lineBox.height > 2, lineBox.width > 2 else { continue }

            let capturedCandidate = SendableBox(value: candidate)
            let boundsForRange: @Sendable (Range<String.Index>) -> CGRect? = { range in
                guard let roiBox = try? capturedCandidate.value.boundingBox(for: range)?.boundingBox else {
                    return nil
                }
                let fullBox = CoordinateSpace.roiToFullNormalized(roiBox, roi: clampedROI)
                let rect = CoordinateSpace.visionToCocoa(
                    normalized: fullBox,
                    displayCocoaFrame: displayCocoaFrame
                )
                guard rect.width > 2, rect.height > 2 else { return nil }
                return rect
            }

            elements.append(ScreenElement(
                text: rawString,
                frame: lineBox,
                source: .ocr,
                windowID: nil,
                displayID: displayID,
                axElement: nil,
                boundsForRange: boundsForRange
            ))
        }
        return elements
    }

    private func clampROI(_ roi: CGRect) -> CGRect {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clipped = roi.intersection(full)
        guard !clipped.isNull, clipped.width >= 0.02, clipped.height >= 0.02 else {
            return full
        }
        return clipped
    }

    private func buildCustomWords(from terms: [String]) -> [String] {
        var set = Set<String>()
        for term in terms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            set.insert(trimmed)
            for token in trimmed.split(whereSeparator: { $0.isWhitespace }) where token.count >= 2 {
                set.insert(String(token))
            }
        }
        return Array(set)
    }
}
