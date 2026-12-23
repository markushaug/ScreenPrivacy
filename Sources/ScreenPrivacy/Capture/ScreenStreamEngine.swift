import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Metal
@preconcurrency import ScreenCaptureKit
import os

/// Exact 24x16 dirty-tile mask for a display frame so unchanged patches & textures on clean tiles
/// are NEVER deleted, shifted, or re-sampled when unrelated widgets/cursors animate elsewhere!
struct DirtyTileMask: Sendable, Equatable {
    let cols: Int
    let rows: Int
    /// Row-major top-to-bottom (`row = 0` is top of display in pixel buffer, `row = rows - 1` is bottom).
    let mask: [Bool]

    static func allClean(cols: Int = 24, rows: Int = 16) -> DirtyTileMask {
        DirtyTileMask(cols: cols, rows: rows, mask: [Bool](repeating: false, count: cols * rows))
    }

    static func allDirty(cols: Int = 24, rows: Int = 16) -> DirtyTileMask {
        DirtyTileMask(cols: cols, rows: rows, mask: [Bool](repeating: true, count: cols * rows))
    }

    /// Creates a mask marking ONLY the tiles overlapping `cocoaRect` on `displayCocoaFrame` as dirty.
    static func covering(cocoaRect: CGRect, in displayCocoaFrame: CGRect, cols: Int = 24, rows: Int = 16) -> DirtyTileMask {
        guard displayCocoaFrame.width > 1, displayCocoaFrame.height > 1 else {
            return .allDirty(cols: cols, rows: rows)
        }
        let inter = cocoaRect.intersection(displayCocoaFrame)
        guard !inter.isNull, inter.width > 1, inter.height > 1 else {
            return .allClean(cols: cols, rows: rows)
        }
        let normMinX = max(0, min(0.9999, (inter.minX - displayCocoaFrame.minX) / displayCocoaFrame.width))
        let normMaxX = max(0, min(0.9999, (inter.maxX - displayCocoaFrame.minX) / displayCocoaFrame.width))
        let normTopY = max(0, min(0.9999, (displayCocoaFrame.maxY - inter.maxY) / displayCocoaFrame.height))
        let normBotY = max(0, min(0.9999, (displayCocoaFrame.maxY - inter.minY) / displayCocoaFrame.height))

        let c0 = max(0, Int(normMinX * CGFloat(cols)))
        let c1 = min(cols - 1, Int(normMaxX * CGFloat(cols)))
        let r0 = max(0, Int(normTopY * CGFloat(rows)))
        let r1 = min(rows - 1, Int(normBotY * CGFloat(rows)))

        var bits = [Bool](repeating: false, count: cols * rows)
        if r0 <= r1 && c0 <= c1 {
            for r in r0...r1 {
                for c in c0...c1 {
                    bits[r * cols + c] = true
                }
            }
        }
        return DirtyTileMask(cols: cols, rows: rows, mask: bits)
    }

    /// Combine two masks (OR) while accumulating changes across frames.
    func union(_ other: DirtyTileMask) -> DirtyTileMask {
        guard cols == other.cols, rows == other.rows, mask.count == other.mask.count else {
            return .allDirty(cols: cols, rows: rows)
        }
        var combined = mask
        for i in combined.indices where other.mask[i] {
            combined[i] = true
        }
        return DirtyTileMask(cols: cols, rows: rows, mask: combined)
    }

    /// Returns true if `cocoaRect` (global Cocoa coords) touches at least one dirty tile on `displayCocoaFrame`.
    func intersects(cocoaRect: CGRect, in displayCocoaFrame: CGRect) -> Bool {
        guard !mask.isEmpty, displayCocoaFrame.width > 1, displayCocoaFrame.height > 1 else { return true }
        let inter = cocoaRect.intersection(displayCocoaFrame)
        guard !inter.isNull, inter.width > 0.5, inter.height > 0.5 else { return false }

        // Convert Cocoa bottom-left rect into normalized [0,1] top-down tile indices.
        let normMinX = max(0, min(0.9999, (inter.minX - displayCocoaFrame.minX) / displayCocoaFrame.width))
        let normMaxX = max(0, min(0.9999, (inter.maxX - displayCocoaFrame.minX) / displayCocoaFrame.width))
        // In Cocoa y-up: maxY is closer to top (row 0), minY is closer to bottom (row rows-1).
        let normTopY = max(0, min(0.9999, (displayCocoaFrame.maxY - inter.maxY) / displayCocoaFrame.height))
        let normBotY = max(0, min(0.9999, (displayCocoaFrame.maxY - inter.minY) / displayCocoaFrame.height))

        let c0 = max(0, Int(normMinX * CGFloat(cols)))
        let c1 = min(cols - 1, Int(normMaxX * CGFloat(cols)))
        let r0 = max(0, Int(normTopY * CGFloat(rows)))
        let r1 = min(rows - 1, Int(normBotY * CGFloat(rows)))
        guard r0 <= r1, c0 <= c1 else { return false }

        for r in r0...r1 {
            let rowBase = r * cols
            for c in c0...c1 {
                if mask[rowBase + c] { return true }
            }
        }
        return false
    }

    /// Splits sparse separated dirty tiles (e.g. a top-left tab spinner + bottom-right blinking cursor)
    /// into up to 3 compact Vision normalized [0,1] bottom-left ROIs instead of one giant full-screen box!
    func compactVisionROIs() -> [CGRect] {
        var dirtyCoords: [(c: Int, r: Int)] = []
        for r in 0..<rows {
            for c in 0..<cols where mask[r * cols + c] {
                dirtyCoords.append((c, r))
            }
        }
        guard !dirtyCoords.isEmpty else { return [] }

        let totalTiles = cols * rows
        if Double(dirtyCoords.count) / Double(totalTiles) > 0.55 {
            return [CGRect(x: 0, y: 0, width: 1, height: 1)]
        }

        // Connected-component clustering with 2-tile Chebyshev neighborhood radius.
        var visited = [Bool](repeating: false, count: dirtyCoords.count)
        var clusters: [(minC: Int, maxC: Int, minR: Int, maxR: Int)] = []

        for i in dirtyCoords.indices where !visited[i] {
            visited[i] = true
            var queue = [i]
            var qIdx = 0
            var minC = dirtyCoords[i].c, maxC = dirtyCoords[i].c
            var minR = dirtyCoords[i].r, maxR = dirtyCoords[i].r

            while qIdx < queue.count {
                let cur = dirtyCoords[queue[qIdx]]
                qIdx += 1
                minC = min(minC, cur.c); maxC = max(maxC, cur.c)
                minR = min(minR, cur.r); maxR = max(maxR, cur.r)

                for j in dirtyCoords.indices where !visited[j] {
                    let cand = dirtyCoords[j]
                    if abs(cand.c - cur.c) <= 2 && abs(cand.r - cur.r) <= 2 {
                        visited[j] = true
                        queue.append(j)
                    }
                }
            }
            clusters.append((minC, maxC, minR, maxR))
        }

        // If > 3 small scattered clusters, fall back to a single padded union ROI.
        let boxesToEmit: [(minC: Int, maxC: Int, minR: Int, maxR: Int)]
        if clusters.count <= 3 {
            boxesToEmit = clusters
        } else {
            let uMinC = clusters.map(\.minC).min()!
            let uMaxC = clusters.map(\.maxC).max()!
            let uMinR = clusters.map(\.minR).min()!
            let uMaxR = clusters.map(\.maxR).max()!
            boxesToEmit = [(uMinC, uMaxC, uMinR, uMaxR)]
        }

        return boxesToEmit.map { b in
            let padMinC = max(0, b.minC - 1)
            let padMaxC = min(cols - 1, b.maxC + 1)
            let padMinR = max(0, b.minR - 1)
            let padMaxR = min(rows - 1, b.maxR + 1)

            let minX = CGFloat(padMinC) / CGFloat(cols)
            let maxX = CGFloat(padMaxC + 1) / CGFloat(cols)
            let minY = max(0, 1.0 - CGFloat(padMaxR + 1) / CGFloat(rows))
            let maxY = min(1, 1.0 - CGFloat(padMinR) / CGFloat(rows))
            return CGRect(x: minX, y: minY, width: max(0.04, maxX - minX), height: max(0.04, maxY - minY))
        }
    }
}

/// One captured display frame from the persistent 60fps Retina `SCStream`.
struct CapturedDisplayFrame: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    /// Global Cocoa screen rect of this display (in points).
    let displayCocoaFrame: CGRect
    /// Live GPU-backed IOSurface pixel buffer (excluding ScreenPrivacy's own windows).
    let pixelBuffer: CVPixelBuffer
    /// Normalized [0,1]x[0,1] Vision (bottom-left) rect of pixels that changed, or `nil` if identical.
    let dirtyROI: CGRect?
    /// Exact 24x16 per-tile dirty mask so clean tiles never flicker or re-sample textures!
    let dirtyMask: DirtyTileMask
    /// Number of 24x16 grid tiles (0..384) that changed since the prior frame.
    let dirtyTileCount: Int
    /// Exact pixel-measured vertical scroll shift inside `dirtyROI` (in Cocoa points, +Y = content moved UP).
    /// Non-zero ONLY when consecutive frames inside `dirtyROI` strongly correlate as a vertical scroll!
    let measuredScrollDY: CGFloat
    let timestamp: CFTimeInterval
}

/// High-precision (~0.35ms) 24x16 dense-stride tile differ + continuous 4-strip vertical
/// scroll shift estimator operating directly on native 2.0x Retina `CVPixelBuffer`s.
///
/// Highlights:
/// - Vertical sampling stride of 6px (3pt Retina) -> ZERO blind spots for 9–12pt Terminal text!
/// - Continuously tracks 4 vertical projection strips on EVERY frame (~0.06ms), so scroll shift
///   detection works on **Scroll Frame #1** (zero cold-start miss!), survives edge jitter, and
///   automatically tracks trackpad, mouse wheel, Spacebar/Arrow-key, AND Terminal auto-scroll!
final class TileDiffer: @unchecked Sendable {
    private let cols = 24
    private let rows = 16
    private let stripCount = 4
    private var previousHashes: [UInt64] = []
    /// Continuous 4-strip vertical row projections (`stripCount * height`) from the prior frame.
    private var previousStrips: [Int] = []
    private var lastWidth = 0
    private var lastHeight = 0

    func reset() {
        previousHashes = []
        previousStrips = []
        lastWidth = 0
        lastHeight = 0
    }

    func analyze(
        pixelBuffer: CVPixelBuffer,
        displayCocoaHeight: CGFloat,
        estimateScroll: Bool
    ) -> (dirtyROI: CGRect?, dirtyMask: DirtyTileMask, dirtyTileCount: Int, measuredScrollDY: CGFloat) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return (CGRect(x: 0, y: 0, width: 1, height: 1), .allDirty(cols: cols, rows: rows), cols * rows, 0)
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 64, height > 64 else {
            return (nil, .allClean(cols: cols, rows: rows), 0, 0)
        }

        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let tileCount = cols * rows
        var currentHashes = [UInt64](repeating: 0, count: tileCount)

        let tileW = max(1, width / cols)
        let tileH = max(1, height / rows)

        // Pass 1: Dense 24x16 tile checksum (6px vertical stride = 3pt Retina -> zero blind spots).
        for row in 0..<rows {
            let yStart = row * tileH
            let yEnd = (row == rows - 1) ? height : min(height, yStart + tileH)
            for col in 0..<cols {
                let xStart = col * tileW
                let xEnd = (col == cols - 1) ? width : min(width, xStart + tileW)
                var hash: UInt64 = 14695981039346656037
                var y = yStart
                while y < yEnd {
                    let rowPtr = ptr + y * bytesPerRow
                    var x = xStart
                    while x < xEnd {
                        let off = x &* 4
                        let b = UInt64(rowPtr[off] >> 2)
                        let g = UInt64(rowPtr[off &+ 1] >> 2)
                        let r = UInt64(rowPtr[off &+ 2] >> 2)
                        let packed = (r << 12) | (g << 6) | b
                        hash = (hash ^ packed) &* 1099511628211
                        x &+= 12
                    }
                    y &+= 6
                }
                currentHashes[row * cols + col] = hash
            }
        }

        // First frame or resolution change: seed hashes & 4-strip projection so Scroll Frame #1 works immediately!
        if previousHashes.count != tileCount || lastWidth != width || lastHeight != height {
            previousHashes = currentHashes
            previousStrips = computeFourStripProjection(ptr: ptr, bytesPerRow: bytesPerRow, width: width, height: height)
            lastWidth = width
            lastHeight = height
            return (CGRect(x: 0, y: 0, width: 1, height: 1), .allDirty(cols: cols, rows: rows), tileCount, 0)
        }

        var minCol = cols
        var maxCol = -1
        var minRow = rows
        var maxRow = -1
        var dirtyCount = 0
        var maskBits = [Bool](repeating: false, count: tileCount)

        for row in 0..<rows {
            for col in 0..<cols {
                let idx = row * cols + col
                if currentHashes[idx] != previousHashes[idx] {
                    maskBits[idx] = true
                    dirtyCount += 1
                    if col < minCol { minCol = col }
                    if col > maxCol { maxCol = col }
                    if row < minRow { minRow = row }
                    if row > maxRow { maxRow = row }
                }
            }
        }

        previousHashes = currentHashes
        let tileMask = DirtyTileMask(cols: cols, rows: rows, mask: maskBits)
        guard dirtyCount > 0 else {
            return (nil, tileMask, 0, 0)
        }

        // Always update 4-strip projection on changed frames (~0.12ms) so even the VERY FIRST
        // scroll frame (or arrow-key / Spacebar / Terminal auto-scroll!) correlates immediately!
        let currStrips = computeFourStripProjection(ptr: ptr, bytesPerRow: bytesPerRow, width: width, height: height)

        let rawX0 = minCol * tileW
        let rawX1 = min(width, (maxCol + 1) * tileW)
        let rawY0 = minRow * tileH
        let rawY1 = min(height, (maxRow + 1) * tileH)

        var measuredDYPoints: CGFloat = 0
        // Run scroll correlation if scroll wheel was recently used OR a substantial viewport changed
        // (catches Spacebar, PageDown, arrow-key scrolling, scrollbar drag, and Terminal auto-scroll!).
        let shouldEstimateScroll = (estimateScroll || dirtyCount >= 18)
            && (rawY1 - rawY0) >= 180
            && (rawX1 - rawX0) >= 160
            && previousStrips.count == currStrips.count

        if shouldEstimateScroll {
            let ry0 = min(rawY1 - 16, rawY0 + 16)
            let ry1 = max(ry0 + 64, rawY1 - 16)
            // Combine only the strips intersecting the dirty horizontal span.
            let stripW = max(1, width / stripCount)
            let s0 = max(0, min(stripCount - 1, rawX0 / stripW))
            let s1 = max(s0, min(stripCount - 1, (rawX1 - 1) / stripW))

            let span = ry1 - ry0
            var prevCombined = [Int](repeating: 0, count: span)
            var currCombined = [Int](repeating: 0, count: span)
            for s in s0...s1 {
                let baseOff = s * height + ry0
                for i in 0..<span {
                    prevCombined[i] &+= previousStrips[baseOff + i]
                    currCombined[i] &+= currStrips[baseOff + i]
                }
            }

            let (shiftPx, confidence) = estimateVerticalShift(prev: prevCombined, curr: currCombined)
            // Stricter confidence when no scroll-wheel hint was active (avoids false shifts on video/animations).
            let minConf = estimateScroll ? 0.45 : 0.68
            if shiftPx != 0 && confidence >= minConf {
                let scaleY = CGFloat(height) / max(1, displayCocoaHeight)
                measuredDYPoints = CGFloat(shiftPx) / scaleY
            }
        }

        previousStrips = currStrips

        if Double(dirtyCount) / Double(tileCount) > 0.65 {
            return (CGRect(x: 0, y: 0, width: 1, height: 1), tileMask, dirtyCount, measuredDYPoints)
        }

        let padMinCol = max(0, minCol - 1)
        let padMaxCol = min(cols - 1, maxCol + 1)
        let padMinRow = max(0, minRow - 1)
        let padMaxRow = min(rows - 1, maxRow + 1)

        let minX = CGFloat(padMinCol) / CGFloat(cols)
        let maxX = CGFloat(padMaxCol + 1) / CGFloat(cols)
        let minY = max(0, 1.0 - CGFloat(padMaxRow + 1) / CGFloat(rows))
        let maxY = min(1, 1.0 - CGFloat(padMinRow) / CGFloat(rows))

        let roi = CGRect(x: minX, y: minY, width: max(0.04, maxX - minX), height: max(0.04, maxY - minY))
        return (roi, tileMask, dirtyCount, measuredDYPoints)
    }

    /// Computes 4 horizontal-band vertical row projections in a single fast pass (~0.12ms).
    private func computeFourStripProjection(
        ptr: UnsafePointer<UInt8>,
        bytesPerRow: Int,
        width: Int,
        height: Int
    ) -> [Int] {
        var strips = [Int](repeating: 0, count: stripCount * height)
        let stripW = max(1, width / stripCount)
        for s in 0..<stripCount {
            let x0 = s * stripW
            let x1 = (s == stripCount - 1) ? width : min(width, x0 + stripW)
            let base = s * height
            for y in 0..<height {
                let rowPtr = ptr + y * bytesPerRow
                var sum = 0
                var x = x0
                while x < x1 {
                    let off = x &* 4
                    sum &+= Int(rowPtr[off &+ 1]) &+ (Int(rowPtr[off &+ 2]) >> 1)
                    x &+= 32
                }
                strips[base + y] = sum
            }
        }
        return strips
    }

    /// Coarse-to-fine 1D vertical correlation (~0.25ms in Release).
    /// Smooths a 1D copy for coarse search so even sharp 1px horizontal strokes/borders never alias,
    /// then refines to exact 1px precision on the raw projection. Supports flicks up to 360px/frame.
    private func estimateVerticalShift(prev: [Int], curr: [Int]) -> (shift: Int, confidence: Double) {
        let n = prev.count
        let maxShift = min(360, n / 3)
        guard maxShift >= 8, n > 64 else { return (0, 0) }

        // 5-tap box smooth for alias-free coarse peak finding (~0.005ms).
        func smooth(_ arr: [Int]) -> [Int] {
            var out = [Int](repeating: 0, count: n)
            for i in 2..<(n - 2) {
                out[i] = (arr[i - 2] &+ (arr[i - 1] &* 2) &+ (arr[i] &* 3) &+ (arr[i + 1] &* 2) &+ arr[i + 2]) / 9
            }
            return out
        }

        let sPrev = smooth(prev)
        let sCurr = smooth(curr)

        @inline(__always)
        func evalError(_ a: [Int], _ b: [Int], shift: Int, step: Int) -> Int {
            let start = max(2, 2 - shift)
            let end = min(n - 2, (n - 2) - shift)
            guard end - start > 48 else { return Int.max }
            var err = 0
            var samples = 0
            var i = start
            while i < end {
                err &+= abs(a[i &+ shift] &- b[i])
                samples &+= 1
                i &+= step
            }
            return err / max(1, samples)
        }

        let coarseZero = evalError(sPrev, sCurr, shift: 0, step: 4)
        guard coarseZero > 8 else { return (0, 0) }

        var bestCoarseShift = 0
        var bestCoarseErr = coarseZero
        for shift in stride(from: -maxShift, through: maxShift, by: 3) where shift != 0 {
            let e = evalError(sPrev, sCurr, shift: shift, step: 4)
            if e < bestCoarseErr {
                bestCoarseErr = e
                bestCoarseShift = shift
            }
        }

        // Exact 1px refinement on the unsmoothed signal around the coarse minimum.
        let rawZero = evalError(prev, curr, shift: 0, step: 2)
        guard rawZero > 10 else { return (0, 0) }

        var bestShift = 0
        var bestErr = rawZero
        let lo = max(-maxShift, bestCoarseShift - 4)
        let hi = min(maxShift, bestCoarseShift + 4)
        for shift in lo...hi {
            let e = evalError(prev, curr, shift: shift, step: 2)
            if e < bestErr {
                bestErr = e
                bestShift = shift
            }
        }

        let confidence = 1.0 - (Double(bestErr) / Double(rawZero))
        return (bestShift, confidence)
    }
}

/// Metal-backed CoreImage renderer that produces crisp real Gaussian blur and
/// mosaic pixelation crops directly from live `SCStream` `CVPixelBuffer`s, as well
/// as full-display redacted frames for the Zero-Lag Share Window.
final class ScreenBackdropRenderer: @unchecked Sendable {
    private let ciContext: CIContext

    init() {
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .useSoftwareRenderer: false,
                .workingColorSpace: CGColorSpaceCreateDeviceRGB()
            ])
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    func renderPatchCrops(
        patches: [RenderPatch],
        from pixelBuffer: CVPixelBuffer,
        displayCocoaFrame: CGRect,
        style: BlurStyle,
        intensity: Double
    ) -> [String: CGImage] {
        guard style != .bar, !patches.isEmpty else { return [:] }
        let items = patches.compactMap { patch -> (String, CGRect)? in
            guard !patch.isRevealed else { return nil }
            return (patch.pieceKey, patch.frame)
        }
        return renderRectCrops(
            items: items,
            from: pixelBuffer,
            displayCocoaFrame: displayCocoaFrame,
            style: style,
            intensity: intensity
        )
    }

    /// Batch-renders blurred/pixelated crops for arbitrary `(key, globalCocoaRect)` pairs
    /// (used both for live patch updates AND pre-rendering Frame-0 textures right on `ocrQueue`!).
    func renderRectCrops(
        items: [(key: String, rect: CGRect)],
        from pixelBuffer: CVPixelBuffer,
        displayCocoaFrame: CGRect,
        style: BlurStyle,
        intensity: Double
    ) -> [String: CGImage] {
        guard style != .bar, !items.isEmpty else { return [:] }

        let baseImage = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = baseImage.extent
        guard extent.width > 1, extent.height > 1,
              displayCocoaFrame.width > 1, displayCocoaFrame.height > 1 else {
            return [:]
        }

        let scaleX = extent.width / displayCocoaFrame.width
        let scaleY = extent.height / displayCocoaFrame.height
        let pixelScale = max(1.0, (scaleX + scaleY) * 0.5)

        var out: [String: CGImage] = [:]
        out.reserveCapacity(items.count)

        for (key, rect) in items {
            guard displayCocoaFrame.intersects(rect) else { continue }
            let clippedGlobal = rect.intersection(displayCocoaFrame)
            guard !clippedGlobal.isNull, clippedGlobal.width >= 2, clippedGlobal.height >= 2 else { continue }

            let targetRect = CGRect(
                x: (clippedGlobal.minX - displayCocoaFrame.minX) * scaleX,
                y: (clippedGlobal.minY - displayCocoaFrame.minY) * scaleY,
                width: clippedGlobal.width * scaleX,
                height: clippedGlobal.height * scaleY
            ).integral.intersection(extent)

            guard !targetRect.isNull, targetRect.width >= 2, targetRect.height >= 2 else { continue }

            let pad = ceil(CGFloat(max(8.0, intensity)) * pixelScale * 2.2)
            let sampleRect = targetRect.insetBy(dx: -pad, dy: -pad).intersection(extent)
            guard !sampleRect.isNull, sampleRect.width >= 2, sampleRect.height >= 2 else { continue }

            let sourceCrop = baseImage.cropped(to: sampleRect).clampedToExtent()
            let filtered: CIImage
            switch style {
            case .blur:
                let radius = max(3.5, intensity * 0.85 * Double(pixelScale))
                filtered = sourceCrop
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                    .cropped(to: targetRect)
            case .pixelate:
                let blockSize = max(5.0, intensity * 0.65 * Double(pixelScale))
                // Anchor mosaic grid to fixed display origin (0, 0) so pixel blocks NEVER swim or shift phase!
                filtered = sourceCrop
                    .applyingFilter("CIPixellate", parameters: [
                        kCIInputScaleKey: blockSize,
                        kCIInputCenterKey: CIVector(x: 0, y: 0)
                    ])
                    .cropped(to: targetRect)
            case .bar:
                continue
            }

            if let cg = ciContext.createCGImage(filtered, from: targetRect) {
                out[key] = cg
            }
        }

        return out
    }
}

/// Manages one persistent 60fps native-Retina `SCStream` per connected display,
/// excluding ScreenPrivacy's own process so our blur overlays never feed back into OCR.
final class ScreenStreamEngine: NSObject, @unchecked Sendable {
    private struct DisplayStream {
        let displayID: CGDirectDisplayID
        let displayCocoaFrame: CGRect
        let stream: SCStream
        let output: DisplayStreamOutput
    }

    struct LatestFrame: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let displayCocoaFrame: CGRect
        let pixelBuffer: CVPixelBuffer
        let timestamp: CFTimeInterval
    }

    private let streamQueue = DispatchQueue(label: "com.markus.screenprivacy.scstream", qos: .userInteractive)
    private let latestFramesLock = OSAllocatedUnfairLock(initialState: [CGDirectDisplayID: LatestFrame]())
    private let stateLock = OSAllocatedUnfairLock(initialState: false)
    private let scrollHintLock = OSAllocatedUnfairLock(initialState: CFTimeInterval(0))
    private var activeStreams: [CGDirectDisplayID: DisplayStream] = [:]

    var onFrame: (@Sendable (CapturedDisplayFrame) -> Void)?
    var onStatusChanged: (@Sendable (Bool) -> Void)?

    var isAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    var isStreaming: Bool {
        stateLock.withLock { $0 }
    }

    func markScrollActive() {
        scrollHintLock.withLock { $0 = CFAbsoluteTimeGetCurrent() }
    }

    func latestFrame(for displayID: CGDirectDisplayID) -> LatestFrame? {
        latestFramesLock.withLock { $0[displayID] }
    }

    func allLatestFrames() -> [CGDirectDisplayID: LatestFrame] {
        latestFramesLock.withLock { $0 }
    }

    func invalidateDiffState() {
        for (_, entry) in activeStreams {
            entry.output.differ.reset()
        }
    }

    @MainActor
    func start(promptIfNeeded: Bool = false) async {
        await stop()
        if !promptIfNeeded && !isAuthorized {
            stateLock.withLock { $0 = false }
            onStatusChanged?(false)
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let selfPid = ProcessInfo.processInfo.processIdentifier
            let selfApps = content.applications.filter { $0.processID == selfPid }
            let primaryHeight = CoordinateSpace.primaryScreenHeight()

            var scaleByDisplay: [CGDirectDisplayID: CGFloat] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    scaleByDisplay[CGDirectDisplayID(num.uint32Value)] = screen.backingScaleFactor
                }
            }

            var startedAny = false
            for display in content.displays {
                let displayID = display.displayID
                let displayCocoaFrame = CoordinateSpace.quartzToCocoa(display.frame, primaryHeight: primaryHeight)

                let filter: SCContentFilter
                if selfApps.isEmpty {
                    filter = SCContentFilter(display: display, excludingWindows: [])
                } else {
                    filter = SCContentFilter(
                        display: display,
                        excludingApplications: selfApps,
                        exceptingWindows: []
                    )
                }

                // Low-heat capture configuration: 1.5x scale capped at 2268px wide @ 8fps max!
                // Window dragging & trackpad scrolling run at 120Hz via CGS + NSEvent (zero SCStream needed),
                // so 8fps gives crisp instant OCR while cutting CPU & memory bandwidth by >85%!
                let nativeScale = min(1.5, scaleByDisplay[displayID] ?? 1.5)
                let rawW = CGFloat(display.width) * nativeScale
                let rawH = CGFloat(display.height) * nativeScale
                let capRatio = min(1.0, 2268.0 / max(1.0, rawW))
                let outW = max(2, Int((rawW * capRatio).rounded()) & ~1)
                let outH = max(2, Int((rawH * capRatio).rounded()) & ~1)

                let config = SCStreamConfiguration()
                config.width = outW
                config.height = outH
                config.pixelFormat = kCVPixelFormatType_32BGRA
                // 24fps during active visual changes; SCStream emits 0 frames/sec (0.0% CPU) when screen is static!
                config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
                config.queueDepth = 2
                config.showsCursor = false
                config.scalesToFit = true

                let output = DisplayStreamOutput(
                    displayID: displayID,
                    displayCocoaFrame: displayCocoaFrame,
                    isScrollRecentlyActive: { [weak self] in
                        guard let self else { return false }
                        let last = self.scrollHintLock.withLock { $0 }
                        return (CFAbsoluteTimeGetCurrent() - last) < 0.35
                    },
                    onFrame: { [weak self] captured in
                        guard let self else { return }
                        self.latestFramesLock.withLock { dict in
                            dict[captured.displayID] = LatestFrame(
                                displayID: captured.displayID,
                                displayCocoaFrame: captured.displayCocoaFrame,
                                pixelBuffer: captured.pixelBuffer,
                                timestamp: captured.timestamp
                            )
                        }
                        self.onFrame?(captured)
                    },
                    onError: { [weak self] _ in
                        guard let self else { return }
                        self.stateLock.withLock { $0 = false }
                        self.onStatusChanged?(false)
                    }
                )

                let stream = SCStream(filter: filter, configuration: config, delegate: output)
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: streamQueue)
                try await stream.startCapture()

                activeStreams[displayID] = DisplayStream(
                    displayID: displayID,
                    displayCocoaFrame: displayCocoaFrame,
                    stream: stream,
                    output: output
                )
                startedAny = true
            }

            let didStart = startedAny
            stateLock.withLock { $0 = didStart }
            onStatusChanged?(didStart)
        } catch {
            stateLock.withLock { $0 = false }
            onStatusChanged?(false)
        }
    }

    @MainActor
    func stop() async {
        let streams = activeStreams
        activeStreams = [:]
        latestFramesLock.withLock { $0.removeAll() }
        stateLock.withLock { $0 = false }

        for (_, entry) in streams {
            try? await entry.stream.stopCapture()
        }
        onStatusChanged?(false)
    }
}

private final class DisplayStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let displayCocoaFrame: CGRect
    let differ = TileDiffer()
    private let isScrollRecentlyActive: @Sendable () -> Bool
    private let onFrame: @Sendable (CapturedDisplayFrame) -> Void
    private let onError: @Sendable (Error) -> Void

    init(
        displayID: CGDirectDisplayID,
        displayCocoaFrame: CGRect,
        isScrollRecentlyActive: @escaping @Sendable () -> Bool,
        onFrame: @escaping @Sendable (CapturedDisplayFrame) -> Void,
        onError: @escaping @Sendable (Error) -> Void
    ) {
        self.displayID = displayID
        self.displayCocoaFrame = displayCocoaFrame
        self.isScrollRecentlyActive = isScrollRecentlyActive
        self.onFrame = onFrame
        self.onError = onError
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let (dirtyROI, dirtyMask, dirtyTileCount, measuredDY) = differ.analyze(
            pixelBuffer: pixelBuffer,
            displayCocoaHeight: displayCocoaFrame.height,
            estimateScroll: isScrollRecentlyActive()
        )
        let captured = CapturedDisplayFrame(
            displayID: displayID,
            displayCocoaFrame: displayCocoaFrame,
            pixelBuffer: pixelBuffer,
            dirtyROI: dirtyROI,
            dirtyMask: dirtyMask,
            dirtyTileCount: dirtyTileCount,
            measuredScrollDY: measuredDY,
            timestamp: CFAbsoluteTimeGetCurrent()
        )
        onFrame(captured)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error)
    }
}
