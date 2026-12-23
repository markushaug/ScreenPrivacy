import AppKit
import ApplicationServices
import CoreGraphics

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: inout CGWindowID) -> AXError

/// Background-safe Accessibility tree scanner.
///
/// Runs completely off `@MainActor` so slow IPC to unresponsive apps NEVER stalls
/// the 120Hz window-motion display link. Attaches exact `CGWindowID`s via
/// `_AXUIElementGetWindow` and skips completely occluded background windows.
final class AccessibilityScanner: @unchecked Sendable {
    /// Maximum elements per window / total per full pass to bound worst-case latency (<6ms on native apps).
    let maxElementsPerWindow = 1200
    let maxTotalElements = 3000
    let maxDepth = 28

    /// Per-app AX IPC timeout in seconds (default macOS timeout is 6.0s!).
    private let axTimeoutSeconds: Float = 0.12

    private static let containerRoles: Set<String> = [
        "AXWindow", "AXApplication", "AXScrollArea", "AXSplitGroup", "AXGroup",
        "AXTabGroup", "AXToolbar", "AXTable", "AXOutline", "AXRow", "AXColumn",
        "AXList", "AXBrowser", "AXSheet", "AXDrawer", "AXPopover", "AXWebArea",
        "AXMenu", "AXMenuBar", "AXMenuBarItem", "AXLayoutArea", "AXRuler", "AXColorWell"
    ]

    /// Roles whose `kAXValueAttribute` holds actual visible text rendered on screen.
    private static let valueTextRoles: Set<String> = [
        "AXStaticText", "AXTextField", "AXTextArea", "AXComboBox", "AXValueIndicator"
    ]

    /// Native control & table roles whose `kAXValueAttribute` or `kAXTitleAttribute` displays visible text
    /// in Finder, Mail, Notes, Calendar, System Settings, sidebars, and native macOS apps.
    private static let titleControlRoles: Set<String> = [
        "AXHeading", "AXCell", "AXMenuItem", "AXCheckBox", "AXButton", "AXRadioButton", "AXLink"
    ]

    /// Image & avatar popup roles that never render direct text of their own (prevents blurring profile faces).
    private static let nonTextLeafRoles: Set<String> = [
        "AXImage", "AXPopUpButton", "AXUnknown"
    ]

    /// Common invisible screen-reader aria-label prefixes placed on profile avatar buttons in browsers/web apps.
    private static let avatarLabelPrefixes: [String] = [
        "avatar", "account menu", "google-konto:", "google account:", "profile picture", "profilbild"
    ]

    /// Known macOS web browser owner names (as reported by `CGWindowListCopyWindowInfo`).
    private static let browserOwnerNames: Set<String> = [
        "google chrome",
        "google chrome canary",
        "google chrome beta",
        "chromium",
        "brave browser",
        "brave browser beta",
        "brave browser nightly",
        "arc",
        "microsoft edge",
        "microsoft edge beta",
        "microsoft edge canary",
        "vivaldi",
        "opera",
        "opera gx",
        "safari",
        "safari technology preview",
        "firefox",
        "firefox developer edition",
        "firefox nightly",
        "zen",
        "zen browser",
        "orion",
        "dia",
        "comet",
        "atlas",
        "chatgpt atlas"
    ]

    /// Roles we must NEVER enter while searching browser native chrome for the URL address bar.
    private static let addressBarSkipRoles: Set<String> = [
        "AXWebArea", "AXMenu", "AXMenuBar", "AXSheet", "AXPopover",
        "AXTable", "AXOutline", "AXList"
    ]

    private static let addressBarKeywords: [String] = [
        "address", "adress", "adresse", "omnibox", "location", "url",
        "indirizzo", "dirección", "endereço", "адрес", "アドレス", "地址", "주소"
    ]

    private static let addressBarRejectKeywords: [String] = [
        "find", "suchen", "filter", "devtools", "console", "tab search", "search tabs"
    ]

    static func isBrowserApp(ownerName: String) -> Bool {
        let lower = ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if browserOwnerNames.contains(lower) { return true }
        return lower.hasPrefix("google chrome")
            || lower.hasPrefix("brave browser")
            || lower.hasPrefix("microsoft edge")
            || lower.hasPrefix("firefox")
            || lower.hasPrefix("safari")
    }

    /// Fast scan of ONLY the frontmost visible window (typically 5–15ms).
    /// Runs detection right here on the caller's background queue so `kAXBoundsForRange`
    /// IPC calls never touch `@MainActor`.
    func scanFrontmostAndDetect(
        snapshots: [WindowSnapshot],
        pipeline: DetectionPipeline,
        appFilter: AppFilterConfig = .all
    ) -> (windowID: CGWindowID, regions: [BlurRegion])? {
        guard AXIsProcessTrusted() else { return nil }
        guard let frontWin = snapshots.first(where: { $0.ownerPID != ProcessInfo.processInfo.processIdentifier }) else {
            return nil
        }
        guard appFilter.shouldProtect(appName: frontWin.ownerName) else {
            return (frontWin.windowID, [])
        }

        let primaryHeight = CoordinateSpace.primaryScreenHeight()
        let appElement = AXUIElementCreateApplication(frontWin.ownerPID)
        AXUIElementSetMessagingTimeout(appElement, axTimeoutSeconds)

        guard let axWindow = findAXWindow(matching: frontWin, in: appElement, primaryHeight: primaryHeight) else {
            return nil
        }

        var elements: [ScreenElement] = []
        var visited = 0
        walk(
            axWindow,
            windowID: frontWin.windowID,
            windowFrame: frontWin.frame,
            primaryHeight: primaryHeight,
            depth: 0,
            visited: &visited,
            limit: maxElementsPerWindow,
            into: &elements
        )
        let regions = pipeline.regions(for: elements)
        return (frontWin.windowID, regions)
    }

    /// Scans all visible, non-occluded windows in front-to-back Z-order and runs detection
    /// on the caller's background queue.
    func scanAllVisibleAndDetect(
        snapshots: [WindowSnapshot],
        pipeline: DetectionPipeline,
        appFilter: AppFilterConfig = .all
    ) -> [BlurRegion] {
        guard AXIsProcessTrusted() else { return [] }
        let elements = scanAllVisibleWindows(snapshots: snapshots, appFilter: appFilter)
        return pipeline.regions(for: elements)
    }

    /// Scans all visible, non-occluded windows and returns raw `ScreenElement`s.
    func scanAllVisibleWindows(
        snapshots: [WindowSnapshot]? = nil,
        appFilter: AppFilterConfig = .all
    ) -> [ScreenElement] {
        guard AXIsProcessTrusted() else { return [] }
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let ordered = snapshots ?? WindowRegistry.captureSnapshots(excludingWindowIDs: [])
        guard !ordered.isEmpty else { return [] }

        let primaryHeight = CoordinateSpace.primaryScreenHeight()

        // Group visible, non-occluded windows by owner PID while preserving Z-order.
        // Skip our own app windows so users can freely edit their terms in Settings.
        var visibleWindowsByPID: [pid_t: [WindowSnapshot]] = [:]
        var pidOrder: [pid_t] = []
        for win in ordered {
            if win.ownerPID == selfPid { continue }
            if !appFilter.shouldProtect(appName: win.ownerName) { continue }
            if WindowRegistry.isWindowCompletelyOccluded(win, in: ordered) { continue }
            if visibleWindowsByPID[win.ownerPID] == nil {
                pidOrder.append(win.ownerPID)
            }
            visibleWindowsByPID[win.ownerPID, default: []].append(win)
        }

        var results: [ScreenElement] = []
        var totalVisited = 0

        for pid in pidOrder {
            if totalVisited >= maxTotalElements { break }
            guard let targetWindows = visibleWindowsByPID[pid] else { continue }

            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, axTimeoutSeconds)
            guard let axWindows = copyWindows(appElement) else { continue }

            let targetByID = Dictionary(uniqueKeysWithValues: targetWindows.map { ($0.windowID, $0) })

            for axWin in axWindows {
                if totalVisited >= maxTotalElements { break }
                if boolAttribute(axWin, kAXMinimizedAttribute) { continue }

                let matchedSnapshot: WindowSnapshot?
                if let wid = windowID(for: axWin), let snap = targetByID[wid] {
                    matchedSnapshot = snap
                } else if let axFrame = extractFrame(axWin, primaryHeight: primaryHeight) {
                    matchedSnapshot = targetWindows.first {
                        abs($0.frame.origin.x - axFrame.origin.x) < 12 &&
                        abs($0.frame.origin.y - axFrame.origin.y) < 12 &&
                        abs($0.frame.width - axFrame.width) < 12
                    }
                } else {
                    matchedSnapshot = nil
                }

                guard let snap = matchedSnapshot else { continue }

                var winVisited = 0
                let remaining = min(maxElementsPerWindow, maxTotalElements - totalVisited)
                walk(
                    axWin,
                    windowID: snap.windowID,
                    windowFrame: snap.frame,
                    primaryHeight: primaryHeight,
                    depth: 0,
                    visited: &winVisited,
                    limit: remaining,
                    into: &results
                )
                totalVisited += winVisited
            }
        }

        return results
    }

    /// Fast (< 1ms) native Accessibility lookup of browser URL address bars across all visible,
    /// non-occluded browser windows (or one specific `onlyWindowID`).
    /// Never enters `AXWebArea`, so webpage inputs are never matched and zero OCR is needed.
    func scanBrowserAddressBars(
        snapshots: [WindowSnapshot],
        onlyWindowID: CGWindowID? = nil,
        appFilter: AppFilterConfig = .all
    ) -> [BlurRegion] {
        guard AXIsProcessTrusted() else { return [] }
        let selfPid = ProcessInfo.processInfo.processIdentifier
        let primaryHeight = CoordinateSpace.primaryScreenHeight()

        var browserWindowsByPID: [pid_t: [WindowSnapshot]] = [:]
        var pidOrder: [pid_t] = []
        for win in snapshots {
            if win.ownerPID == selfPid { continue }
            if let onlyWindowID, win.windowID != onlyWindowID { continue }
            guard Self.isBrowserApp(ownerName: win.ownerName) else { continue }
            guard appFilter.shouldProtect(appName: win.ownerName) else { continue }
            if WindowRegistry.isWindowCompletelyOccluded(win, in: snapshots) { continue }
            if browserWindowsByPID[win.ownerPID] == nil {
                pidOrder.append(win.ownerPID)
            }
            browserWindowsByPID[win.ownerPID, default: []].append(win)
        }

        guard !pidOrder.isEmpty else { return [] }
        var regions: [BlurRegion] = []

        for pid in pidOrder {
            guard let targetWindows = browserWindowsByPID[pid] else { continue }
            let appElement = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElement, axTimeoutSeconds)
            guard let axWindows = copyWindows(appElement) else { continue }

            let targetByID = Dictionary(uniqueKeysWithValues: targetWindows.map { ($0.windowID, $0) })

            for axWin in axWindows {
                if boolAttribute(axWin, kAXMinimizedAttribute) { continue }

                let matchedSnapshot: WindowSnapshot?
                if let wid = windowID(for: axWin), let snap = targetByID[wid] {
                    matchedSnapshot = snap
                } else if let axFrame = extractFrame(axWin, primaryHeight: primaryHeight) {
                    matchedSnapshot = targetWindows.first {
                        abs($0.frame.origin.x - axFrame.origin.x) < 12 &&
                        abs($0.frame.origin.y - axFrame.origin.y) < 12 &&
                        abs($0.frame.width - axFrame.width) < 12
                    }
                } else {
                    matchedSnapshot = nil
                }

                guard let snap = matchedSnapshot else { continue }
                if let addrRect = findAddressBarRect(
                    in: axWin,
                    snapshot: snap,
                    primaryHeight: primaryHeight
                ) {
                    regions.append(BlurRegion(
                        frame: addrRect,
                        category: .browserAddressBar,
                        source: .accessibility,
                        windowID: snap.windowID,
                        displayID: displayID(for: addrRect)
                    ))
                }
            }
        }

        return regions
    }

    private func findAddressBarRect(
        in axWindow: AXUIElement,
        snapshot: WindowSnapshot,
        primaryHeight: CGFloat
    ) -> CGRect? {
        let isArc = snapshot.ownerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "arc"
        var bestRect: CGRect?
        var bestScore = 0
        var visited = 0
        let visitLimit = 260

        func inspect(element: AXUIElement, depth: Int, inToolbar: Bool) {
            if depth > 12 || visited >= visitLimit { return }
            visited += 1

            let role = copyStringAttribute(element, kAXRoleAttribute) ?? ""
            if Self.addressBarSkipRoles.contains(role) { return }
            if !isArc && role == "AXScrollArea" { return }

            let nextInToolbar = inToolbar || (role == "AXToolbar")

            if role == "AXTextField" || role == "AXComboBox" || (isArc && role == "AXButton") {
                if let f = extractFrame(element, primaryHeight: primaryHeight),
                   f.width >= 100, f.height >= 16, f.height <= 48,
                   f.intersects(snapshot.frame) {
                    let topBandLimit: CGFloat = isArc ? 190 : 145
                    let minYLimit: CGFloat = isArc ? 235 : 185
                    if f.maxY >= snapshot.frame.maxY - topBandLimit &&
                       f.minY >= snapshot.frame.maxY - minYLimit {
                        let id = (copyStringAttribute(element, "AXIdentifier") ?? "").lowercased()
                        let desc = (copyStringAttribute(element, kAXDescriptionAttribute) ?? "").lowercased()
                        let title = (copyStringAttribute(element, kAXTitleAttribute) ?? "").lowercased()
                        let subrole = (copyStringAttribute(element, kAXSubroleAttribute) ?? "").lowercased()
                        let combinedMeta = "\(id) \(desc) \(title)"

                        let isRejected = Self.addressBarRejectKeywords.contains { combinedMeta.contains($0) }
                        if !isRejected {
                            var score = 0
                            if id == "web_browser_address_and_search_field" {
                                score += 100
                            } else if Self.addressBarKeywords.contains(where: { id.contains($0) }) {
                                score += 80
                            }
                            if Self.addressBarKeywords.contains(where: { desc.contains($0) || title.contains($0) }) {
                                score += 80
                            }
                            if nextInToolbar {
                                score += 45
                            }
                            if f.maxY >= snapshot.frame.maxY - 115 {
                                score += 25
                            }
                            if subrole == "axsearchfield" && score < 80 {
                                score -= 45
                            }
                            score += min(25, Int(f.width / 32))

                            // For Arc AXButton fallback, require explicit address/URL metadata.
                            let threshold = (role == "AXButton") ? 80 : 60
                            if score >= threshold && score > bestScore {
                                bestScore = score
                                bestRect = f
                            }
                        }
                    }
                }
                if role == "AXTextField" || role == "AXButton" {
                    return
                }
            }

            guard let children = copyChildren(element) else { return }
            for child in children {
                if visited >= visitLimit { break }
                inspect(element: child, depth: depth + 1, inToolbar: nextInToolbar)
            }
        }

        inspect(element: axWindow, depth: 0, inToolbar: false)

        guard let found = bestRect else { return nil }
        let padded = found.insetBy(dx: -4, dy: -2)
        let bounds = snapshot.frame.insetBy(dx: 2, dy: 2)
        let clipped = padded.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 40, clipped.height >= 14 else { return found }
        return clipped
    }

    // MARK: - Window lookup

    private func findAXWindow(
        matching snapshot: WindowSnapshot,
        in appElement: AXUIElement,
        primaryHeight: CGFloat
    ) -> AXUIElement? {
        // Fast path: focused window usually matches frontmost snapshot.
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let axWin = focused as! AXUIElement
            if windowID(for: axWin) == snapshot.windowID {
                return axWin
            }
        }

        guard let windows = copyWindows(appElement) else { return nil }
        for axWin in windows {
            if windowID(for: axWin) == snapshot.windowID {
                return axWin
            }
        }
        // Fallback by geometry.
        for axWin in windows {
            if let frame = extractFrame(axWin, primaryHeight: primaryHeight),
               abs(frame.origin.x - snapshot.frame.origin.x) < 12,
               abs(frame.origin.y - snapshot.frame.origin.y) < 12 {
                return axWin
            }
        }
        return nil
    }

    func windowID(for element: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        let err = _AXUIElementGetWindow(element, &wid)
        return (err == .success && wid != 0) ? wid : nil
    }

    // MARK: - Tree walk

    private func walk(
        _ element: AXUIElement,
        windowID: CGWindowID,
        windowFrame: CGRect,
        primaryHeight: CGFloat,
        depth: Int,
        visited: inout Int,
        limit: Int,
        into results: inout [ScreenElement]
    ) {
        if depth > maxDepth || visited >= limit { return }
        visited += 1

        let role = copyStringAttribute(element, kAXRoleAttribute) ?? ""

        // Early spatial cull & scroll-container viewport clipping:
        // Narrow `clipFrame` whenever entering an AXScrollArea / AXTable / AXOutline / AXWebArea
        // so scrolled-out rows hidden behind sticky headers/toolbars are never blurred!
        var nextClipFrame = windowFrame
        var cachedFrame: CGRect?
        if Self.containerRoles.contains(role) && role != "AXWindow" && role != "AXApplication" {
            if let f = extractFrame(element, primaryHeight: primaryHeight) {
                cachedFrame = f
                if f.width > 0 && f.height > 0 {
                    let inter = f.intersection(windowFrame)
                    if inter.isNull || inter.width < 2 || inter.height < 2 {
                        return
                    }
                    if role == "AXScrollArea" || role == "AXTable" || role == "AXOutline" || role == "AXWebArea" {
                        nextClipFrame = inter
                    }
                }
            }
        } else if !Self.containerRoles.contains(role) {
            if let el = makeElement(
                from: element,
                role: role,
                windowID: windowID,
                windowFrame: windowFrame,
                primaryHeight: primaryHeight,
                prefetchedFrame: cachedFrame
            ) {
                results.append(el)
            }
        }

        // CRITICAL FOR LARGE TABLES (MoneyMoney, Finder, Mail):
        // AppKit NSTableView / NSOutlineView exposes visible rows via `kAXVisibleRowsAttribute`
        // (while `kAXVisibleChildrenAttribute` returns nil and `kAXChildrenAttribute` returns ALL 10,000 rows!).
        let children: [AXUIElement]?
        if role == "AXTable" || role == "AXOutline" {
            children = copyVisibleRows(element) ?? copyVisibleChildren(element) ?? copyChildren(element)
        } else if role == "AXList" || role == "AXScrollArea" {
            children = copyVisibleChildren(element) ?? copyChildren(element)
        } else {
            children = copyChildren(element)
        }

        guard let children else { return }
        for child in children {
            if visited >= limit { break }
            walk(
                child,
                windowID: windowID,
                windowFrame: nextClipFrame,
                primaryHeight: primaryHeight,
                depth: depth + 1,
                visited: &visited,
                limit: limit,
                into: &results
            )
        }
    }

    // MARK: - Element extraction

    private func makeElement(
        from element: AXUIElement,
        role: String,
        windowID: CGWindowID,
        windowFrame: CGRect,
        primaryHeight: CGFloat,
        prefetchedFrame: CGRect?
    ) -> ScreenElement? {
        // Never treat images, avatars, or button/popup aria-labels as visible text!
        if Self.nonTextLeafRoles.contains(role) {
            return nil
        }

        let isValueText = Self.valueTextRoles.contains(role)
        let isTitleControl = Self.titleControlRoles.contains(role)
        guard isValueText || isTitleControl else {
            return nil
        }

        guard let frame = prefetchedFrame ?? extractFrame(element, primaryHeight: primaryHeight) else { return nil }
        guard frame.width > 2, frame.height > 2 else { return nil }
        guard frame.intersects(windowFrame) else { return nil }

        let text: String?
        if isValueText {
            text = copyStringAttribute(element, kAXValueAttribute)
        } else if role == "AXHeading" || role == "AXCell" {
            guard frame.height <= 56 else { return nil }
            text = copyStringAttribute(element, kAXValueAttribute)
                ?? copyStringAttribute(element, kAXTitleAttribute)
        } else {
            // Button / RadioButton / Link / MenuItem / CheckBox:
            // Reject square icon/avatar buttons (e.g. 36x36 or 41x44 toolbar icons) and tall cards.
            guard frame.height <= 36, frame.width > frame.height * 1.35 else { return nil }
            // Never read kAXDescriptionAttribute (invisible aria-label/alt text).
            let raw = copyStringAttribute(element, kAXValueAttribute)
                ?? copyStringAttribute(element, kAXTitleAttribute)
            if let raw {
                let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if Self.avatarLabelPrefixes.contains(where: { lower.hasPrefix($0) }) {
                    return nil
                }
                // Ignore Chrome tab titles with synthetic " - Memory usage - ..." suffix (OCR handles tab glyphs cleanly).
                if role == "AXRadioButton" && lower.contains(" - memory usage - ") {
                    return nil
                }
            }
            text = raw
        }

        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        return ScreenElement(
            text: text,
            frame: frame,
            source: .accessibility,
            windowID: windowID,
            displayID: displayID(for: frame),
            axElement: element
        )
    }

    private func copyWindows(_ app: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement] else { return nil }
        return array
    }

    private func copyChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement] else { return nil }
        return array
    }

    private func copyVisibleChildren(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXVisibleChildrenAttribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement], !array.isEmpty else { return nil }
        return array
    }

    private func copyVisibleRows(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXVisibleRowsAttribute as CFString, &value)
        guard err == .success, let array = value as? [AXUIElement], !array.isEmpty else { return nil }
        return array
    }

    /// Fast (<0.3ms) hit-test finding the exact scrollable sub-pane (`AXScrollArea` / `AXWebArea` / `AXTable`)
    /// under `cocoaPoint` inside `window` so 120Hz trackpad scrolling ONLY shifts blurs inside that exact pane
    /// (leaving left sidebars, toolbars, and sticky headers 100% stationary!).
    func scrollViewportInfo(
        at cocoaPoint: CGPoint,
        in window: WindowSnapshot
    ) -> (viewportRect: CGRect, scrollElement: AXUIElement?) {
        let fallbackRect = CGRect(
            x: window.frame.minX,
            y: window.frame.minY,
            width: window.frame.width,
            height: max(40, window.frame.height - 54)
        )
        guard AXIsProcessTrusted() else { return (fallbackRect, nil) }

        let primaryHeight = CoordinateSpace.primaryScreenHeight()
        let quartzPt = CGPoint(x: cocoaPoint.x, y: primaryHeight - cocoaPoint.y)
        let appElement = AXUIElementCreateApplication(window.ownerPID)
        AXUIElementSetMessagingTimeout(appElement, 0.035)

        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appElement, Float(quartzPt.x), Float(quartzPt.y), &hitRef) == .success,
              var current = hitRef else {
            return (fallbackRect, nil)
        }

        var bestScrollFrame: CGRect?
        var bestScrollEl: AXUIElement?
        for _ in 0..<14 {
            let role = copyStringAttribute(current, kAXRoleAttribute) ?? ""
            if role == "AXScrollArea" || role == "AXWebArea" || role == "AXTable" || role == "AXOutline" {
                if let f = extractFrame(current, primaryHeight: primaryHeight) {
                    let clipped = f.intersection(window.frame)
                    if !clipped.isNull, clipped.width >= 160, clipped.height >= 140 {
                        bestScrollFrame = clipped
                        bestScrollEl = current
                        if role == "AXScrollArea" || role == "AXWebArea" { break }
                    }
                }
            }
            if role == "AXWindow" || role == "AXApplication" { break }

            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = parentRef else {
                break
            }
            current = (parent as! AXUIElement)
        }

        if let bestScrollFrame {
            return (bestScrollFrame, bestScrollEl)
        }
        return (fallbackRect, nil)
    }

    /// Reads the vertical scrollbar normalized position (`0.0` = top, `1.0` = bottom) if exposed by an `AXScrollArea`.
    func verticalScrollBarValue(of scrollElement: AXUIElement?) -> Double? {
        guard let scrollElement else { return nil }
        var barRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(scrollElement, kAXVerticalScrollBarAttribute as CFString, &barRef) == .success,
              let bar = barRef else {
            return nil
        }
        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXValueAttribute as CFString, &valRef) == .success,
              let num = valRef as? NSNumber else {
            return nil
        }
        return num.doubleValue
    }

    private func boolAttribute(_ element: AXUIElement, _ attr: String) -> Bool {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        guard err == .success else { return false }
        if let num = value as? NSNumber { return num.boolValue }
        return false
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    func extractFrame(_ element: AXUIElement, primaryHeight: CGFloat? = nil) -> CGRect? {
        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue)
        let sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue)
        guard posErr == .success, sizeErr == .success else { return nil }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard let pv = posValue, CFGetTypeID(pv) == AXValueGetTypeID() else { return nil }
        guard let sv = sizeValue, CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        AXValueGetValue(pv as! AXValue, .cgPoint, &point)
        AXValueGetValue(sv as! AXValue, .cgSize, &size)

        let topLeftRect = CGRect(origin: point, size: size)
        return CoordinateSpace.quartzToCocoa(topLeftRect, primaryHeight: primaryHeight)
    }

    private func displayID(for cocoaRect: CGRect) -> CGDirectDisplayID {
        let quartz = CoordinateSpace.cocoaToQuartz(cocoaRect)
        let center = CGPoint(x: quartz.midX, y: quartz.midY)
        var display: CGDirectDisplayID = CGMainDisplayID()
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(center, 1, &display, &count) == .success, count > 0 {
            return display
        }
        return CGMainDisplayID()
    }
}
