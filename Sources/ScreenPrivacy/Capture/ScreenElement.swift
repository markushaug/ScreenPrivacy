import Foundation
import CoreGraphics
import ApplicationServices

/// Thread-safe coordinate helpers between Quartz (top-left origin, y-down),
/// Cocoa/AppKit (bottom-left origin, y-up), and Vision normalized [0,1] (bottom-left, y-up).
enum CoordinateSpace {
    /// Height of the primary display in points. Thread-safe (uses CoreGraphics, not NSScreen).
    static func primaryScreenHeight() -> CGFloat {
        let bounds = CGDisplayBounds(CGMainDisplayID())
        return bounds.height > 0 ? bounds.height : 900
    }

    /// Convert Quartz global rect (top-left origin) to Cocoa global rect (bottom-left origin).
    static func quartzToCocoa(_ rect: CGRect, primaryHeight: CGFloat? = nil) -> CGRect {
        let h = primaryHeight ?? primaryScreenHeight()
        return CGRect(
            x: rect.origin.x,
            y: h - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    /// Convert Cocoa global rect (bottom-left origin) to Quartz global rect (top-left origin).
    static func cocoaToQuartz(_ rect: CGRect, primaryHeight: CGFloat? = nil) -> CGRect {
        let h = primaryHeight ?? primaryScreenHeight()
        return CGRect(
            x: rect.origin.x,
            y: h - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }

    /// Convert Vision normalized box [0,1]x[0,1] (bottom-left origin) inside a display's
    /// Cocoa frame directly into global Cocoa screen coordinates.
    static func visionToCocoa(normalized: CGRect, displayCocoaFrame: CGRect) -> CGRect {
        CGRect(
            x: displayCocoaFrame.minX + normalized.minX * displayCocoaFrame.width,
            y: displayCocoaFrame.minY + normalized.minY * displayCocoaFrame.height,
            width: normalized.width * displayCocoaFrame.width,
            height: normalized.height * displayCocoaFrame.height
        )
    }

    /// Convert a Vision ROI-relative normalized rect into full-image normalized coordinates.
    static func roiToFullNormalized(_ box: CGRect, roi: CGRect) -> CGRect {
        CGRect(
            x: roi.origin.x + box.origin.x * roi.width,
            y: roi.origin.y + box.origin.y * roi.height,
            width: box.width * roi.width,
            height: box.height * roi.height
        )
    }

    /// Snap a Cocoa rect to exact Retina pixel boundaries (0.5pt) with constant width/height
    /// so boxes glide at 120Hz without 1pt height breathing or subpixel shimmer.
    static func snap(_ rect: CGRect) -> CGRect {
        let x = (rect.origin.x * 2.0).rounded() * 0.5
        let y = (rect.origin.y * 2.0).rounded() * 0.5
        let w = max(4, ceil(rect.size.width))
        let h = max(4, ceil(rect.size.height))
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// Snapshot of one visible on-screen window in front-to-back Z-order.
struct WindowSnapshot: Sendable, Equatable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    /// Global screen rect in Cocoa coordinates (bottom-left origin, y-up).
    var frame: CGRect
    /// Global screen rect in Quartz coordinates (top-left origin, y-down).
    var quartzFrame: CGRect
    /// 0 = frontmost visible window, increasing back-to-front.
    let zIndex: Int
    let layer: Int
}

/// Anchors a blur region to an owning window's top-left corner so dragging or
/// resizing the window moves the blur at 120Hz with zero drift.
struct WindowAnchor: Sendable, Equatable {
    let windowID: CGWindowID
    let offsetFromLeft: CGFloat
    let offsetFromTop: CGFloat
    let width: CGFloat
    let height: CGFloat

    init(rect: CGRect, in window: WindowSnapshot) {
        self.windowID = window.windowID
        self.offsetFromLeft = rect.minX - window.frame.minX
        self.offsetFromTop = window.frame.maxY - rect.maxY
        self.width = rect.width
        self.height = rect.height
    }

    init(windowID: CGWindowID, offsetFromLeft: CGFloat, offsetFromTop: CGFloat, width: CGFloat, height: CGFloat) {
        self.windowID = windowID
        self.offsetFromLeft = offsetFromLeft
        self.offsetFromTop = offsetFromTop
        self.width = width
        self.height = height
    }

    /// Resolve back into global Cocoa screen coordinates for the window's latest frame.
    func resolvedFrame(in windowFrame: CGRect) -> CGRect {
        CGRect(
            x: windowFrame.minX + offsetFromLeft,
            y: windowFrame.maxY - offsetFromTop - height,
            width: width,
            height: height
        )
    }
}

/// Where a piece of on-screen text came from.
enum ElementSource: Sendable, Equatable {
    case accessibility
    case ocr
}

/// A single piece of text found on screen together with its position, in
/// global (screen) coordinates using the Cocoa convention (origin bottom-left).
struct ScreenElement: @unchecked Sendable {
    let text: String
    let frame: CGRect
    let source: ElementSource
    let windowID: CGWindowID?
    let displayID: CGDirectDisplayID
    let axElement: AXUIElement?
    let boundsForRange: (@Sendable (Range<String.Index>) -> CGRect?)?

    init(
        text: String,
        frame: CGRect,
        source: ElementSource,
        windowID: CGWindowID? = nil,
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        axElement: AXUIElement? = nil,
        boundsForRange: (@Sendable (Range<String.Index>) -> CGRect?)? = nil
    ) {
        self.text = text
        self.frame = frame
        self.source = source
        self.windowID = windowID
        self.displayID = displayID
        self.axElement = axElement
        self.boundsForRange = boundsForRange
    }
}

/// The category of a sensitive match, used for per-type toggles and styling.
enum SensitiveCategory: String, CaseIterable, Codable, Sendable {
    case email
    case phone
    case creditCard
    case iban
    case currency
    case address
    case url
    case ssn
    case ipAddress
    case secret
    case face
    case qrCode
    case browserAddressBar
    case customArea
    case customRegex
    case userTerm
    case personName
    case place
    case organization

    var displayName: String {
        switch self {
        case .email: return "Emails"
        case .phone: return "Phone numbers"
        case .creditCard: return "Credit cards"
        case .iban: return "Bank accounts (IBAN)"
        case .currency: return "Money & amounts ($ / €)"
        case .address: return "Addresses"
        case .url: return "Web links"
        case .ssn: return "ID numbers"
        case .ipAddress: return "IP addresses"
        case .secret: return "Passwords & keys"
        case .face: return "Faces in photos & videos"
        case .qrCode: return "QR codes & barcodes"
        case .browserAddressBar: return "Browser address bar"
        case .customArea: return "Custom areas"
        case .customRegex: return "Custom regex"
        case .userTerm: return "Hidden words"
        case .personName: return "People's names"
        case .place: return "Locations"
        case .organization: return "Companies"
        }
    }

    /// Categories representing 2D visual objects that should NOT horizontally merge with neighboring text words.
    var isVisualBlock: Bool {
        switch self {
        case .face, .qrCode, .browserAddressBar, .customArea:
            return true
        default:
            return false
        }
    }
}

/// A concrete sensitive hit: a character range inside a `ScreenElement`'s text
/// plus the category that matched.
struct SensitiveMatch: Sendable {
    let category: SensitiveCategory
    let range: Range<String.Index>
    let matchedText: String
}

/// A blur region output from the detection pipeline, in global Cocoa coordinates.
struct BlurRegion: Sendable, Equatable {
    let frame: CGRect
    let category: SensitiveCategory
    let source: ElementSource
    let windowID: CGWindowID?
    let displayID: CGDirectDisplayID

    init(
        frame: CGRect,
        category: SensitiveCategory,
        source: ElementSource = .accessibility,
        windowID: CGWindowID? = nil,
        displayID: CGDirectDisplayID = CGMainDisplayID()
    ) {
        self.frame = frame
        self.category = category
        self.source = source
        self.windowID = windowID
        self.displayID = displayID
    }
}

/// A live tracked blur patch anchored to a window with temporal smoothing & scroll state.
struct TrackedPatch: Sendable, Equatable {
    let id: UUID
    let source: ElementSource
    let category: SensitiveCategory
    var anchor: WindowAnchor?
    var fallbackFrame: CGRect
    var scrollOffsetX: CGFloat
    var scrollOffsetY: CGFloat
    var lastSeenAt: CFTimeInterval
    /// True if confirmed by Vision `.accurate` (or Accessibility) so a noisy `.fast` pass never drops it on clean tiles.
    var isHighConfidence: Bool
    let displayID: CGDirectDisplayID

    init(
        id: UUID = UUID(),
        source: ElementSource,
        category: SensitiveCategory,
        anchor: WindowAnchor?,
        fallbackFrame: CGRect,
        scrollOffsetX: CGFloat = 0,
        scrollOffsetY: CGFloat = 0,
        lastSeenAt: CFTimeInterval,
        isHighConfidence: Bool = false,
        displayID: CGDirectDisplayID
    ) {
        self.id = id
        self.source = source
        self.category = category
        self.anchor = anchor
        self.fallbackFrame = fallbackFrame
        self.scrollOffsetX = scrollOffsetX
        self.scrollOffsetY = scrollOffsetY
        self.lastSeenAt = lastSeenAt
        self.isHighConfidence = isHighConfidence
        self.displayID = displayID
    }

    /// Resolve current global Cocoa rect given the latest window map.
    /// Returns `nil` if the owning window is no longer visible on screen.
    func resolvedFrame(windowsByID: [CGWindowID: WindowSnapshot]) -> (frame: CGRect, window: WindowSnapshot?)? {
        if let anchor {
            guard let win = windowsByID[anchor.windowID] else {
                return nil
            }
            var rect = anchor.resolvedFrame(in: win.frame)
            rect.origin.x += scrollOffsetX
            rect.origin.y += scrollOffsetY
            let clipped = rect.intersection(win.frame)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return nil }
            return (clipped, win)
        } else {
            var rect = fallbackFrame
            rect.origin.x += scrollOffsetX
            rect.origin.y += scrollOffsetY
            return (rect, nil)
        }
    }
}

/// Final render-ready visible piece of a blur patch (already mathematically subtracted against
/// ALL higher-Z windows so zero pixels ever bleed over foreground windows).
struct RenderPatch: Sendable, Equatable {
    /// Owning logical patch ID (shared across pieces if split by an occluder, used for hover-to-reveal).
    let id: UUID
    /// Unique render key per visible piece (`"<uuid>#<pieceIdx>"`).
    let pieceKey: String
    /// Visible non-occluded global Cocoa screen rect.
    let frame: CGRect
    let category: SensitiveCategory
    let displayID: CGDirectDisplayID
    /// 0.0 = idle, 0.01..<1.0 = mouse hovering & charging reveal progress, 1.0 = revealed.
    let hoverProgress: CGFloat
    /// True once hovered longer than the configured dwell delay (temporarily unblurs into a subtle box).
    let isRevealed: Bool

    init(
        id: UUID,
        pieceKey: String? = nil,
        frame: CGRect,
        category: SensitiveCategory,
        displayID: CGDirectDisplayID,
        hoverProgress: CGFloat = 0,
        isRevealed: Bool = false
    ) {
        self.id = id
        self.pieceKey = pieceKey ?? id.uuidString
        self.frame = frame
        self.category = category
        self.displayID = displayID
        self.hoverProgress = hoverProgress
        self.isRevealed = isRevealed
    }
}

/// Geometry helper that fuses overlapping or closely adjacent same-line text boxes
/// (e.g. `[Alex]` + `[Rivera]` or `[Email:]` + `[alex@example.com]`) into a single smooth pill.
enum BoxMerger {
    /// Returns true if two rects either overlap OR sit right next to each other on the same text line.
    static func shouldMergeTextRects(_ a: CGRect, _ b: CGRect) -> Bool {
        let inter = a.intersection(b)
        if !inter.isNull {
            let interArea = inter.width * inter.height
            let minArea = max(1, min(a.width * a.height, b.width * b.height))
            if interArea / minArea >= 0.22 {
                return true
            }
        }

        let minH = min(a.height, b.height)
        let maxH = max(a.height, b.height)
        guard minH > 2, maxH <= minH * 1.8 else { return false }

        // Require >= 52% vertical line overlap so adjacent lines above/below never merge vertically.
        let vOverlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        guard vOverlap >= minH * 0.52 else { return false }

        // Horizontal gap between the two boxes on the same line:
        // Bridges 1–3 space/punctuation widths (~24pt on body text, ~50pt on slide headlines),
        // without bridging separate table columns.
        let gapX = max(a.minX, b.minX) - min(a.maxX, b.maxX)
        let maxAllowedGap = max(24.0, minH * 1.40)
        return gapX <= maxAllowedGap
    }

    static func shouldMergeVisualRects(_ a: CGRect, _ b: CGRect) -> Bool {
        let inter = a.intersection(b)
        guard !inter.isNull else { return false }
        let interArea = inter.width * inter.height
        let minArea = max(1, min(a.width * a.height, b.width * b.height))
        return interArea / minArea >= 0.45
    }

    /// Spatial deadband check: returns true when `incoming` represents the exact same stationary box
    /// as `existing` within normal Vision `.fast`/`.accurate`/AX sub-box variance (<= 6pt),
    /// allowing us to keep `existing` 100% locked in place with zero pixel shimmer or edge jumping!
    static func isWithinStationaryDeadband(existing: CGRect, incoming: CGRect) -> Bool {
        // 1. All 4 edges within 6pt deadband -> keep existing locked!
        if abs(existing.minX - incoming.minX) <= 6.5 &&
           abs(existing.maxX - incoming.maxX) <= 7.5 &&
           abs(existing.minY - incoming.minY) <= 5.0 &&
           abs(existing.maxY - incoming.maxY) <= 5.0 {
            return true
        }
        // 2. Existing pill already cleanly covers incoming with minimal vertical difference (e.g. merged pill vs sub-token).
        if existing.insetBy(dx: -3, dy: -3).contains(incoming) &&
           abs(existing.height - incoming.height) <= 8.0 &&
           existing.width <= incoming.width * 1.45 {
            return true
        }
        return false
    }
}
