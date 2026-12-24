import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

extension LiveTracker {
    // MARK: - Background Accessibility Scanning (with Spatial Deadband Lock)

    func scheduleDebouncedFrontAXScan(delay: TimeInterval = 0.06) {
        axDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleFrontAXScan()
            }
        }
        axDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func scheduleFrontAXScan() {
        guard isRunning, overlay.isEnabled, !isFrontAXScanning, !isActivelyDragging else { return }
        // Never overwrite 120Hz trackpad-gliding patches mid-flick with 30–50ms delayed AX IPC!
        // A clean settle AX scan runs automatically 120ms after scrolling stops.
        guard !isActivelyTrackpadScrolling else { return }
        guard AXIsProcessTrusted() else { return }

        isFrontAXScanning = true
        let captureSnapshots = lastSnapshots
        let captureWindowsByID = lastWindowsByID
        let scrollAtT0 = cumulativeScrollYByDisplay
        let pipeline = makePipeline()
        let axScanner = scanner
        let appFilter = settings.appFilterConfig
        let wantAddressBar = settings.hideBrowserAddressBar
        let frontWinID = captureSnapshots.first(where: { $0.ownerPID != selfPID })?.windowID

        axQueue.async { [weak self] in
            let scanResult = axScanner.scanFrontmostAndDetect(
                snapshots: captureSnapshots,
                pipeline: pipeline,
                appFilter: appFilter
            )
            let addrRegions = wantAddressBar && frontWinID != nil
                ? axScanner.scanBrowserAddressBars(
                    snapshots: captureSnapshots,
                    onlyWindowID: frontWinID,
                    appFilter: appFilter
                )
                : []

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFrontAXScanning = false
                self.lastFrontAXCompleteTime = CFAbsoluteTimeGetCurrent()
                guard self.isRunning, self.overlay.isEnabled else { return }
                guard !self.isActivelyTrackpadScrolling else { return }

                if wantAddressBar && self.settings.hideBrowserAddressBar, let frontWinID {
                    self.applyAddressBarRegions(
                        addrRegions,
                        restrictedToWindowID: frontWinID,
                        captureSnapshots: captureSnapshots,
                        captureWindowsByID: captureWindowsByID,
                        recompose: scanResult == nil
                    )
                }

                guard let (windowID, rawRegions) = scanResult else { return }

                // Compensate for any trackpad scrolling that happened during the ~8ms AX IPC walk!
                let compensated = rawRegions.map { r -> BlurRegion in
                    let dy = (self.cumulativeScrollYByDisplay[r.displayID] ?? 0) - (scrollAtT0[r.displayID] ?? 0)
                    guard abs(dy) > 0.5 else { return r }
                    var f = r.frame
                    if let vp = self.activeScrollViewportRect, self.activeScrollWindowID == windowID {
                        if vp.contains(CGPoint(x: f.midX, y: f.midY)) {
                            f.origin.y += dy
                        }
                    } else {
                        f.origin.y += dy
                    }
                    return BlurRegion(frame: f, category: r.category, source: r.source, windowID: r.windowID, displayID: r.displayID)
                }

                self.applyAXRegions(
                    compensated,
                    restrictedToWindowID: windowID,
                    captureSnapshots: captureSnapshots,
                    captureWindowsByID: captureWindowsByID
                )
            }
        }
    }

    func scheduleFullAXScan() {
        guard isRunning, overlay.isEnabled, !isFullAXScanning, !isActivelyDragging, !isActivelyTrackpadScrolling else { return }
        if isScrollingRecently && streamEngine.isStreaming { return }
        guard AXIsProcessTrusted() else { return }
        isFullAXScanning = true

        let captureSnapshots = lastSnapshots
        let captureWindowsByID = lastWindowsByID
        let pipeline = makePipeline()
        let axScanner = scanner
        let appFilter = settings.appFilterConfig
        let wantAddressBar = settings.hideBrowserAddressBar

        axQueue.async { [weak self] in
            let regions = axScanner.scanAllVisibleAndDetect(
                snapshots: captureSnapshots,
                pipeline: pipeline,
                appFilter: appFilter
            )
            let addrRegions = wantAddressBar
                ? axScanner.scanBrowserAddressBars(
                    snapshots: captureSnapshots,
                    appFilter: appFilter
                )
                : []

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFullAXScanning = false
                let rerun = self.needsFollowUpFullAXScan
                self.needsFollowUpFullAXScan = false
                guard self.isRunning, self.overlay.isEnabled else { return }
                if self.isScrollingRecently { return }

                if wantAddressBar && self.settings.hideBrowserAddressBar {
                    self.applyAddressBarRegions(
                        addrRegions,
                        restrictedToWindowID: nil,
                        captureSnapshots: captureSnapshots,
                        captureWindowsByID: captureWindowsByID,
                        recompose: false
                    )
                } else if !self.addressBarPatches.isEmpty {
                    self.addressBarPatches.removeAll()
                }

                self.applyAXRegions(
                    regions,
                    restrictedToWindowID: nil,
                    captureSnapshots: captureSnapshots,
                    captureWindowsByID: captureWindowsByID
                )
                if rerun {
                    self.scheduleFullAXScan()
                }
            }
        }
    }

    func applyAddressBarRegions(
        _ regions: [BlurRegion],
        restrictedToWindowID: CGWindowID?,
        captureSnapshots: [WindowSnapshot],
        captureWindowsByID: [CGWindowID: WindowSnapshot],
        recompose: Bool
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        var preserved: [TrackedPatch] = []
        var candidatesByWindow: [CGWindowID: TrackedPatch] = [:]

        for patch in addressBarPatches {
            if let onlyWID = restrictedToWindowID, patch.anchor?.windowID != onlyWID {
                preserved.append(patch)
            } else if let wid = patch.anchor?.windowID {
                candidatesByWindow[wid] = patch
            }
        }

        var updated = preserved
        let stationary = !isScrollingRecently

        for region in regions {
            let snappedFrame = CoordinateSpace.snap(region.frame)
            let anchor = WindowRegistry.anchor(
                for: snappedFrame,
                preferredWindowID: region.windowID,
                windowsByID: captureWindowsByID,
                orderedSnapshots: captureSnapshots
            )
            let existing = (anchor?.windowID ?? region.windowID).flatMap { candidatesByWindow[$0] }

            if let existing,
               let (existingRect, _) = existing.resolvedFrame(windowsByID: captureWindowsByID),
               stationary,
               abs(existingRect.minX - snappedFrame.minX) <= 3.0,
               abs(existingRect.maxX - snappedFrame.maxX) <= 3.0,
               abs(existingRect.minY - snappedFrame.minY) <= 3.0,
               abs(existingRect.maxY - snappedFrame.maxY) <= 3.0 {
                var locked = existing
                locked.lastSeenAt = now
                updated.append(locked)
                continue
            }

            updated.append(TrackedPatch(
                id: existing?.id ?? UUID(),
                source: .accessibility,
                category: .browserAddressBar,
                anchor: anchor,
                fallbackFrame: snappedFrame,
                scrollOffsetX: 0,
                scrollOffsetY: 0,
                lastSeenAt: now,
                isHighConfidence: true,
                displayID: region.displayID
            ))
        }

        addressBarPatches = updated
        if recompose {
            recomposeAndRender(forceAllBackdrops: false)
        }
    }

    func applyAXRegions(
        _ regions: [BlurRegion],
        restrictedToWindowID: CGWindowID?,
        captureSnapshots: [WindowSnapshot],
        captureWindowsByID: [CGWindowID: WindowSnapshot]
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        var preserved: [TrackedPatch] = []
        var candidates: [TrackedPatch] = []

        for patch in axPatches {
            if let onlyWID = restrictedToWindowID, patch.anchor?.windowID != onlyWID {
                preserved.append(patch)
            } else {
                candidates.append(patch)
            }
        }

        var usedIDs = Set<UUID>()
        var updated = preserved
        let stationary = !isScrollingRecently

        for region in regions {
            let snappedFrame = CoordinateSpace.snap(region.frame)
            let anchor = WindowRegistry.anchor(
                for: snappedFrame,
                preferredWindowID: region.windowID,
                windowsByID: captureWindowsByID,
                orderedSnapshots: captureSnapshots
            )

            let matched = candidates.first { cand in
                guard !usedIDs.contains(cand.id) else { return false }
                guard cand.anchor?.windowID == anchor?.windowID else { return false }
                guard let (candRect, _) = cand.resolvedFrame(windowsByID: captureWindowsByID) else { return false }
                return rectsMatchForContinuity(candRect, snappedFrame)
            }

            if let matched,
               let (candRect, _) = matched.resolvedFrame(windowsByID: captureWindowsByID),
               stationary && BoxMerger.isWithinStationaryDeadband(existing: candRect, incoming: snappedFrame) {
                usedIDs.insert(matched.id)
                var locked = matched
                locked.lastSeenAt = now
                updated.append(locked)
                continue
            }

            let patchID: UUID
            if let matched {
                usedIDs.insert(matched.id)
                patchID = matched.id
            } else {
                patchID = UUID()
            }

            updated.append(TrackedPatch(
                id: patchID,
                source: .accessibility,
                category: region.category,
                anchor: anchor,
                fallbackFrame: snappedFrame,
                scrollOffsetX: 0,
                scrollOffsetY: 0,
                lastSeenAt: now,
                isHighConfidence: true,
                displayID: region.displayID
            ))
        }

        axPatches = updated
        recomposeAndRender(forceAllBackdrops: false)
    }


    // MARK: - Global Interaction, Instant Drag, Terminal Typing & Scroll Handling

    func setupGlobalInteractionMonitor() {
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp,
            .scrollWheel, .keyDown
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let type = event.type
            let hasPrecise = (type == .scrollWheel) ? event.hasPreciseScrollingDeltas : false
            let scrollDX = (type == .scrollWheel) ? event.scrollingDeltaX : 0
            let scrollDY = (type == .scrollWheel) ? event.scrollingDeltaY : 0
            let phase = (type == .scrollWheel) ? event.phase : []
            let momentumPhase = (type == .scrollWheel) ? event.momentumPhase : []

            // Execute SYNCHRONOUSLY in 0.00ms when already on Main RunLoop (zero async Task hop lag!)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleGlobalEvent(
                        type: type,
                        hasPreciseScroll: hasPrecise,
                        scrollDX: scrollDX,
                        scrollDY: scrollDY,
                        scrollPhase: phase,
                        momentumPhase: momentumPhase
                    )
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleGlobalEvent(
                        type: type,
                        hasPreciseScroll: hasPrecise,
                        scrollDX: scrollDX,
                        scrollDY: scrollDY,
                        scrollPhase: phase,
                        momentumPhase: momentumPhase
                    )
                }
            }
        }
    }

    func handleGlobalEvent(
        type: NSEvent.EventType,
        hasPreciseScroll: Bool,
        scrollDX: CGFloat,
        scrollDY: CGFloat,
        scrollPhase: NSEvent.Phase = [],
        momentumPhase: NSEvent.Phase = []
    ) {
        guard isRunning, overlay.isEnabled else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if type != .mouseMoved {
            lastUserInputTime = now
        }

        switch type {
        case .mouseMoved:
            if settings.hoverRevealEnabled && !lastRenderPatches.isEmpty {
                let mouse = NSEvent.mouseLocation
                let overAny = lastRenderPatches.contains { $0.frame.insetBy(dx: -8, dy: -8).contains(mouse) }
                if overAny || hoveredPatchID != nil {
                    bumpHighRefreshRate(duration: 0.35)
                    recomposeAndRender(forceAllBackdrops: false)
                }
            }

        case .leftMouseDown:
            isLeftMouseDown = true
            bumpHighRefreshRate(duration: 0.9)
            requestBackgroundTopologyRefresh(force: true)

        case .leftMouseDragged:
            isLeftMouseDown = true
            lastDragEventTime = now
            bumpHighRefreshRate(duration: 0.9)
            let (updated, moved, _) = WindowRegistry.fastRefreshBounds(of: lastSnapshots)
            if moved {
                lastWindowMoveTime = now
                applyTopology(updated)
                recomposeAndRender(forceAllBackdrops: false)
            }

        case .leftMouseUp:
            let wasDragging = isActivelyDragging
            isLeftMouseDown = false
            bumpHighRefreshRate(duration: 0.8)
            requestBackgroundTopologyRefresh(force: true)
            scheduleDebouncedFrontAXScan(delay: 0.05)
            if wasDragging {
                recomposeAndRender(forceAllBackdrops: true)
            } else {
                scheduleFrontWindowOCRPass()
            }

        case .scrollWheel:
            let prevScrollTime = lastScrollEventTime
            lastScrollEventTime = now
            bumpHighRefreshRate(duration: 0.90)
            streamEngine.markScrollActive()

            let mouse = NSEvent.mouseLocation
            guard let targetWin = WindowRegistry.topmostWindow(containing: mouse, in: lastSnapshots) else { return }

            // ZERO synchronous AX IPC on `@MainActor`!
            // Set instant fallback viewport (excluding top 52pt titlebar/toolbar) in 0.00ms on Tick #1,
            // and refine to exact `AXScrollArea` sub-pane asynchronously on `axQueue`!
            let isNewGesture = scrollPhase.contains(.began)
                || (now - prevScrollTime) > 0.28
                || activeScrollWindowID != targetWin.windowID

            if isNewGesture {
                activeScrollWindowID = targetWin.windowID
                if activeScrollViewportRect == nil || activeScrollWindowID != targetWin.windowID || !(activeScrollViewportRect?.contains(mouse) ?? false) {
                    activeScrollViewportRect = CGRect(
                        x: targetWin.frame.minX,
                        y: targetWin.frame.minY,
                        width: targetWin.frame.width,
                        height: max(40, targetWin.frame.height - 52)
                    )
                }
                resolveScrollViewportAsync(at: mouse, in: targetWin)
            }

            if settings.scrollPredictionEnabled {
                let scale: CGFloat = hasPreciseScroll ? 1.0 : 14.0
                let contentDX = scrollDX * scale
                let contentDY = -scrollDY * scale

                if abs(contentDX) > 0.05 || abs(contentDY) > 0.05 {
                    applyLiveTrackpadScroll(
                        dx: contentDX,
                        dy: contentDY,
                        in: activeScrollViewportRect ?? targetWin.frame,
                        window: targetWin
                    )
                }
            }

            // Schedule a single crisp settle reconciliation right after finger/momentum scrolling ends!
            let didEnd = momentumPhase.contains(.ended) || (momentumPhase.isEmpty && scrollPhase.contains(.ended))
            scheduleScrollSettleReconcile(delay: didEnd ? 0.04 : 0.15)

        case .keyDown:
            bumpHighRefreshRate(duration: 0.5)
            scheduleDebouncedFrontAXScan(delay: 0.06)
            keystrokeOCRWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    self?.scheduleFrontWindowOCRPass()
                }
            }
            keystrokeOCRWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)

        default:
            break
        }
    }

    /// Shifts ALL active patches inside `viewportRect` at 120Hz (0.0ms latency!) directly from
    /// macOS trackpad/mouse scroll deltas, updating their `WindowAnchor` permanently and keeping
    /// `cumulativeScrollYByDisplay` in sync so in-flight AX & OCR scans land with zero snap-back!
    func applyLiveTrackpadScroll(
        dx: CGFloat,
        dy: CGFloat,
        in viewportRect: CGRect,
        window: WindowSnapshot
    ) {
        // Determine displayID for scroll-compensation accumulator.
        var matchedDisplayID: CGDirectDisplayID?

        func shiftList(_ list: inout [TrackedPatch]) {
            var kept: [TrackedPatch] = []
            kept.reserveCapacity(list.count)

            for var patch in list {
                guard patch.anchor?.windowID == window.windowID else {
                    kept.append(patch)
                    continue
                }
                guard let (rect, _) = patch.resolvedFrame(windowsByID: lastWindowsByID) else {
                    continue
                }
                guard viewportRect.contains(CGPoint(x: rect.midX, y: rect.midY)) else {
                    // Outside the scrolled sub-pane (e.g. left sidebar or top toolbar) -> move 0.0px!
                    kept.append(patch)
                    continue
                }

                matchedDisplayID = patch.displayID
                if let anchor = patch.anchor {
                    patch.anchor = WindowAnchor(
                        windowID: anchor.windowID,
                        offsetFromLeft: anchor.offsetFromLeft + dx,
                        offsetFromTop: anchor.offsetFromTop - dy,
                        width: anchor.width,
                        height: anchor.height
                    )
                } else {
                    patch.fallbackFrame.origin.x += dx
                    patch.fallbackFrame.origin.y += dy
                }

                // Drop immediately once scrolled completely outside the scroll pane (with 24pt margin).
                if let (newRect, _) = patch.resolvedFrame(windowsByID: lastWindowsByID),
                   newRect.intersects(viewportRect.insetBy(dx: -24, dy: -24)) {
                    kept.append(patch)
                }
            }
            list = kept
        }

        shiftList(&axPatches)
        shiftList(&ocrPatches)
        shiftList(&facePatches)
        shiftList(&barcodePatches)

        let nowTs = CFAbsoluteTimeGetCurrent()
        if let dispID = matchedDisplayID {
            cumulativeScrollYByDisplay[dispID, default: 0] += dy
            recordScrollHistory(displayID: dispID, timestamp: nowTs)
        } else {
            for (dispID, frame) in streamEngine.allLatestFrames() where frame.displayCocoaFrame.intersects(viewportRect) {
                cumulativeScrollYByDisplay[dispID, default: 0] += dy
                recordScrollHistory(displayID: dispID, timestamp: nowTs)
            }
        }

        recomposeAndRender(forceAllBackdrops: false)
    }

    func resolveScrollViewportAsync(at mouse: CGPoint, in window: WindowSnapshot) {
        guard !isResolvingScrollViewport else { return }
        isResolvingScrollViewport = true
        let axScanner = scanner
        let wid = window.windowID

        axQueue.async { [weak self] in
            let info = axScanner.scrollViewportInfo(at: mouse, in: window)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isResolvingScrollViewport = false
                if self.activeScrollWindowID == wid {
                    self.activeScrollViewportRect = info.viewportRect
                }
            }
        }
    }

    func scheduleScrollSettleReconcile(delay: TimeInterval) {
        scrollSettleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.overlay.isEnabled else { return }
                // Ensure scrolling truly paused before reconciling exact resting positions.
                guard !self.isActivelyTrackpadScrolling else { return }
                self.scheduleFrontAXScan()
                self.scheduleFrontWindowOCRPass()
            }
        }
        scrollSettleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - AXObserver

    func attachAXObserver(to pid: pid_t) {
        guard pid != selfPID, pid != observedPID else { return }
        detachAXObserver()
        guard AXIsProcessTrusted() else { return }

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let tracker = Unmanaged<LiveTracker>.fromOpaque(refcon).takeUnretainedValue()
            let noteName = notification as String
            Task { @MainActor in
                tracker.handleAXNotification(noteName)
            }
        }

        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let appElement = AXUIElementCreateApplication(pid)
        // Note: Do NOT set AXManualAccessibility on Electron apps — forcing Chromium's virtual DOM AX tree
        // makes apps like OpenCode/VS Code emit 60 AX mutations/sec and burn CPU in both processes!

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [String] = [
            kAXWindowMovedNotification,
            kAXWindowResizedNotification,
            kAXFocusedWindowChangedNotification,
            kAXValueChangedNotification
        ]
        for note in notifications {
            AXObserverAddNotification(observer, appElement, note as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        axObserver = observer
        observedPID = pid
    }

    func detachAXObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        observedPID = 0
    }

    func handleAXNotification(_ name: String) {
        guard isRunning, overlay.isEnabled else { return }
        let now = CFAbsoluteTimeGetCurrent()

        if name == kAXWindowMovedNotification {
            bumpHighRefreshRate(duration: 0.7)
            let (updated, moved, _) = WindowRegistry.fastRefreshBounds(of: lastSnapshots)
            if moved {
                lastWindowMoveTime = now
                applyTopology(updated)
                recomposeAndRender(forceAllBackdrops: false)
            }
        } else if name == kAXValueChangedNotification {
            // Rate-limit rapid streaming AX value mutations (e.g. OpenCode AI streaming) to ~2 Hz max!
            let wait = max(0.08, 0.45 - (now - lastFrontAXCompleteTime))
            scheduleDebouncedFrontAXScan(delay: wait)
        } else {
            bumpHighRefreshRate(duration: 0.6)
            requestBackgroundTopologyRefresh(force: false)
            scheduleDebouncedFrontAXScan(delay: 0.06)
        }
    }

    // MARK: - Workspace & Screen Events

    func setupWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(spaceOrVisibilityChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(spaceOrVisibilityChanged), name: NSWorkspace.didHideApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(spaceOrVisibilityChanged), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
    }

    @objc private func appActivated(_ notification: Notification) {
        guard isRunning, overlay.isEnabled else { return }
        bumpHighRefreshRate(duration: 1.0)
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
            attachAXObserver(to: app.processIdentifier)
        }
        requestBackgroundTopologyRefresh(force: true)
        scheduleDebouncedFrontAXScan(delay: 0.05)
        scheduleFrontWindowOCRPass()
    }

    @objc private func spaceOrVisibilityChanged() {
        guard isRunning, overlay.isEnabled else { return }
        bumpHighRefreshRate(duration: 1.0)
        requestBackgroundTopologyRefresh(force: true)
        streamEngine.invalidateDiffState()
        scheduleFullAXScan()
        scheduleFullOCRPass(forceSweep: true)
    }

    func handleScreensChanged() async {
        guard isRunning else { return }
        startDisplayLink()
        if needsVisualStream && streamEngine.isAuthorized {
            startAccurateWarmupIfNeeded()
            await streamEngine.start()
            scheduleFullOCRPass(forceSweep: true)
        }
    }

}
