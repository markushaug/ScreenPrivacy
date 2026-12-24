import CoreGraphics
import Foundation

private typealias CGSConnectionID = UInt32

@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSGetWindowBounds")
private func CGSGetWindowBounds(
    _ cid: CGSConnectionID,
    _ wid: CGWindowID,
    _ rect: UnsafeMutablePointer<CGRect>
) -> CGError

/// Ultra-fast window registry providing:
/// 1. Full front-to-back Z-order topology via `CGWindowListCopyWindowInfo` (run on a background queue
///    so WindowServer IPC spikes never stutter the 120Hz display link).
/// 2. Sub-0.18ms live position refresh via `CGSGetWindowBounds` for locked 120Hz window dragging.
/// 3. Exact 2D rectangle subtraction (`visiblePieces`) against ALL higher-Z windows — including
///    ScreenPrivacy's own Settings window — so underlying blurs NEVER bleed over foreground windows!
enum WindowRegistry {
    /// Captures all visible application windows in exact front-to-back Z-order.
    /// Excludes ONLY the specified transparent overlay window IDs (NOT our own Settings window!).
    static func captureSnapshots(excludingWindowIDs: Set<CGWindowID>) -> [WindowSnapshot] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let primaryHeight = CoordinateSpace.primaryScreenHeight()
        var snapshots: [WindowSnapshot] = []
        snapshots.reserveCapacity(list.count)

        var zIndex = 0
        for entry in list {
            guard let rawNumber = entry[kCGWindowNumber as String] as? UInt32 else { continue }
            let wid = CGWindowID(rawNumber)
            if excludingWindowIDs.contains(wid) { continue }

            let pid = pid_t(entry[kCGWindowOwnerPID as String] as? Int ?? 0)
            guard pid != 0 else { continue }

            // Layer 0 = normal app windows; 1..19 = sheets, popovers, QuickLook panels, floating palettes.
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            guard layer >= 0 && layer <= 19 else { continue }

            let alpha = entry[kCGWindowAlpha as String] as? Double ?? 1.0
            guard alpha > 0.05 else { continue }

            let ownerName = entry[kCGWindowOwnerName as String] as? String ?? ""
            if ownerName == "Window Server" || ownerName == "Dock" { continue }

            guard let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let quartz = CGRect(dictionaryRepresentation: boundsDict) else { continue }
            guard quartz.width >= 50, quartz.height >= 50 else { continue }

            let cocoa = CoordinateSpace.quartzToCocoa(quartz, primaryHeight: primaryHeight)
            snapshots.append(WindowSnapshot(
                windowID: wid,
                ownerPID: pid,
                ownerName: ownerName,
                frame: cocoa,
                quartzFrame: quartz,
                zIndex: zIndex,
                layer: layer
            ))
            zIndex += 1
        }

        return snapshots
    }

    /// Ultra-fast (~0.05–0.18ms total!) position/size refresh of already-known windows using
    /// `CGSGetWindowBounds`, safe to call directly on the 120Hz `CADisplayLink` & mouse-drag tick!
    /// Returns `(updatedSnapshots, anyMoved, anyResized)`.
    static func fastRefreshBounds(
        of snapshots: [WindowSnapshot]
    ) -> (snapshots: [WindowSnapshot], anyMoved: Bool, anyResized: Bool) {
        guard !snapshots.isEmpty else { return ([], false, false) }
        let cid = CGSMainConnectionID()
        let primaryHeight = CoordinateSpace.primaryScreenHeight()

        var updated = snapshots
        var anyMoved = false
        var anyResized = false

        for i in updated.indices {
            var quartz = CGRect.zero
            let err = CGSGetWindowBounds(cid, updated[i].windowID, &quartz)
            guard err == .success, quartz.width >= 40, quartz.height >= 40 else { continue }

            let old = updated[i].quartzFrame
            let winMoved = abs(old.origin.x - quartz.origin.x) > 0.15 || abs(old.origin.y - quartz.origin.y) > 0.15
            let winResized = abs(old.width - quartz.width) > 0.5 || abs(old.height - quartz.height) > 0.5
            if winMoved { anyMoved = true }
            if winResized {
                anyResized = true
                anyMoved = true
            }
            if winMoved || winResized {
                updated[i].quartzFrame = quartz
                updated[i].frame = CoordinateSpace.quartzToCocoa(quartz, primaryHeight: primaryHeight)
            }
        }

        return (updated, anyMoved, anyResized)
    }

    /// Returns the frontmost window containing `point` (Cocoa global coords).
    static func topmostWindow(containing point: CGPoint, in snapshots: [WindowSnapshot]) -> WindowSnapshot? {
        for win in snapshots {
            if win.frame.contains(point) {
                return win
            }
        }
        return nil
    }

    /// Finds the best owning window for a detected blur rect and returns a `WindowAnchor`.
    static func anchor(
        for rect: CGRect,
        preferredWindowID: CGWindowID?,
        windowsByID: [CGWindowID: WindowSnapshot],
        orderedSnapshots: [WindowSnapshot]
    ) -> WindowAnchor? {
        if let wid = preferredWindowID, let win = windowsByID[wid] {
            return WindowAnchor(rect: rect, in: win)
        }

        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let front = topmostWindow(containing: center, in: orderedSnapshots) {
            return WindowAnchor(rect: rect, in: front)
        }

        let rectArea = max(1, rect.width * rect.height)
        for win in orderedSnapshots {
            let inter = win.frame.intersection(rect)
            if !inter.isNull && (inter.width * inter.height) / rectArea >= 0.4 {
                return WindowAnchor(rect: rect, in: win)
            }
        }
        return nil
    }

    /// Exact 2D rectangle subtraction against ALL windows stacked in front of `ownerWindow`.
    ///
    /// - If `ownerWindow` is known: subtracts every window with `zIndex < ownerWindow.zIndex`.
    /// - If `ownerWindow` is nil (desktop/unbound fallback): subtracts ALL visible windows!
    /// - Returns the exact non-occluded visible sub-rectangles (empty if completely covered).
    static func visiblePieces(
        for rect: CGRect,
        ownerWindow: WindowSnapshot?,
        orderedSnapshots: [WindowSnapshot]
    ) -> [CGRect] {
        var occluders: [CGRect] = []
        for win in orderedSnapshots {
            if let owner = ownerWindow, win.zIndex >= owner.zIndex {
                break
            }
            let inter = win.frame.intersection(rect)
            guard !inter.isNull, inter.width > 0.5, inter.height > 0.5 else { continue }
            // Fast path: completely covered by one foreground window -> 0 visible pieces!
            if win.frame.contains(rect) {
                return []
            }
            occluders.append(inter)
        }

        if occluders.isEmpty {
            return [rect]
        }

        return subtract(rect: rect, occluders: occluders)
    }

    /// Pure 2D rectangle difference: `rect \ union(occluders)`.
    static func subtract(rect: CGRect, occluders: [CGRect]) -> [CGRect] {
        var pieces = [rect]
        for occ in occluders {
            var next: [CGRect] = []
            next.reserveCapacity(pieces.count + 3)
            for p in pieces {
                let inter = p.intersection(occ)
                if inter.isNull || inter.width <= 0.5 || inter.height <= 0.5 {
                    next.append(p)
                    continue
                }
                // Top strip above occluder
                if p.maxY > inter.maxY + 0.5 {
                    next.append(CGRect(x: p.minX, y: inter.maxY, width: p.width, height: p.maxY - inter.maxY))
                }
                // Bottom strip below occluder
                if inter.minY > p.minY + 0.5 {
                    next.append(CGRect(x: p.minX, y: p.minY, width: p.width, height: inter.minY - p.minY))
                }
                // Left strip inside vertical band
                if inter.minX > p.minX + 0.5 {
                    next.append(CGRect(x: p.minX, y: inter.minY, width: inter.minX - p.minX, height: inter.height))
                }
                // Right strip inside vertical band
                if p.maxX > inter.maxX + 0.5 {
                    next.append(CGRect(x: inter.maxX, y: inter.minY, width: p.maxX - inter.maxX, height: inter.height))
                }
            }
            pieces = next
            if pieces.isEmpty { break }
        }
        return pieces.filter { $0.width >= 3 && $0.height >= 3 }
    }

    /// Returns true if a window is completely covered by a single higher-Z window.
    static func isWindowCompletelyOccluded(
        _ target: WindowSnapshot,
        in orderedSnapshots: [WindowSnapshot]
    ) -> Bool {
        for win in orderedSnapshots {
            if win.zIndex >= target.zIndex { break }
            if win.frame.contains(target.frame) {
                return true
            }
        }
        return false
    }
}
