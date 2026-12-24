import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

extension LiveTracker {
    // MARK: - 60fps SCStream + Tile-Exact Anti-Jitter OCR

    func setupStreamCallbacks() {
        streamEngine.onFrame = { [weak self] captured in
            Task { @MainActor [weak self] in
                self?.handleStreamFrame(captured)
            }
        }
        streamEngine.onStatusChanged = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.publishTelemetry()
            }
        }
    }

    func handleStreamFrame(_ captured: CapturedDisplayFrame) {
        guard isRunning, overlay.isEnabled else { return }
        let now = CFAbsoluteTimeGetCurrent()

        // 1. Pixel-measured 60fps scroll tracking ONLY for non-wheel scrolling
        //    (e.g. Spacebar, PageDown, Arrow keys, scrollbar drag, Terminal auto-scroll)!
        //    When `.scrollWheel` events are active, 120Hz trackpad deltas already drive 0.0ms motion!
        if settings.scrollPredictionEnabled,
           (now - lastScrollEventTime) > 0.12,
           let dirtyROI = captured.dirtyROI,
           abs(captured.measuredScrollDY) >= 0.5,
           !isActivelyDragging {
            let dirtyCocoa = CoordinateSpace.visionToCocoa(
                normalized: dirtyROI,
                displayCocoaFrame: captured.displayCocoaFrame
            )
            applyPixelMeasuredScroll(
                dy: captured.measuredScrollDY,
                in: dirtyCocoa,
                displayID: captured.displayID
            )
        }

        // 2. Refresh Metal mosaic textures ONLY when style == .pixelate (Blur & Bar run in 0% CPU hardware!)
        if !lastRenderPatches.isEmpty && settings.blurStyle == .pixelate && !isActivelyDragging {
            if captured.dirtyTileCount > 0 {
                scheduleSelectiveBackdropRender(
                    dirtyMasks: [captured.displayID: captured.dirtyMask],
                    forceAll: false
                )
            }
        }

        // 3. Skip OCR churn while dragging a window (CGSGetWindowBounds locks at 120Hz).
        guard !isActivelyDragging else { return }
        guard captured.dirtyTileCount > 0 else { return }

        let wantsAnyVision = settings.ocrFallbackEnabled
            || settings.enabledCategories.contains(.face)
            || settings.enabledCategories.contains(.qrCode)
        guard wantsAnyVision else { return }

        // Accumulate exact 24x16 dirty tile masks!
        if let existing = pendingFastMasks[captured.displayID] {
            pendingFastMasks[captured.displayID] = existing.union(captured.dirtyMask)
        } else {
            pendingFastMasks[captured.displayID] = captured.dirtyMask
        }

        // Token-Bucket Burst Mode for Fast Vision OCR:
        // - Refills 5.0 tokens/sec up to capacity 4.0.
        // - Fresh changes or active user input (scroll/key/click) fire IMMEDIATELY in 0.0ms (real-time ~15ms blur!).
        // - Sustained passive background animations (e.g. OpenCode streaming for minutes) automatically
        //   pace at ~5 Hz once the 4-frame burst drains — keeping sustained CPU < 5% and laptop cool!
        let refillDT = max(0, now - lastTokenRefillTime)
        lastTokenRefillTime = now
        let userActive = (now - lastUserInputTime) < 0.65 || isScrollingRecently
        // Refill fast during active user input, calm (2.5/s) during passive background app streaming!
        let refillRate: Double = userActive ? 12.0 : 2.5
        fastOCRTokenBucket = min(4.0, fastOCRTokenBucket + refillDT * refillRate)
        let isPassiveMicroAnimation = !userActive && captured.dirtyTileCount <= 2
        let minActiveFloor: CFTimeInterval = 0.065 // up to ~15 Hz during active finger scrolling/typing
        let elapsedSinceFast = now - lastFastOCRStartTime

        let canFireImmediately: Bool
        if isPassiveMicroAnimation {
            // Tiny 1–2 tile background spinner or blinking cursor with zero user input -> calm ~1.2 Hz (<1% CPU!)
            canFireImmediately = elapsedSinceFast >= 0.85
        } else if userActive && elapsedSinceFast >= minActiveFloor {
            canFireImmediately = true
            fastOCRTokenBucket = max(0, fastOCRTokenBucket - 0.5)
        } else if fastOCRTokenBucket >= 1.0 {
            canFireImmediately = true
            fastOCRTokenBucket -= 1.0
        } else {
            canFireImmediately = false
        }

        if canFireImmediately {
            microChangeDrainWorkItem?.cancel()
            microChangeDrainWorkItem = nil
            drainFastOCR()
        } else if microChangeDrainWorkItem == nil {
            let wait: CFTimeInterval
            if isPassiveMicroAnimation {
                wait = max(0.08, 0.85 - elapsedSinceFast)
            } else if userActive {
                wait = max(0.025, minActiveFloor - elapsedSinceFast)
            } else {
                wait = max(0.04, 0.22 - elapsedSinceFast)
            }
            let item = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.microChangeDrainWorkItem = nil
                    self.drainFastOCR()
                }
            }
            microChangeDrainWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
        }

        // True settle debounce on `.accurate` OCR: 0.85s after real content settles
        // (`.fast` already blurred text in ~15ms; `.accurate` only refines stylized/tiny image fonts once calm!).
        if captured.dirtyTileCount >= 3 || (userActive && captured.dirtyTileCount >= 1) {
            if let existingAcc = pendingAccurateMasks[captured.displayID] {
                pendingAccurateMasks[captured.displayID] = existingAcc.union(captured.dirtyMask)
            } else {
                pendingAccurateMasks[captured.displayID] = captured.dirtyMask
            }
            scheduleDebouncedAccurateSettlePass(delay: 0.85)
        }
    }

    func recordScrollHistory(displayID: CGDirectDisplayID, timestamp: CFTimeInterval) {
        let curY = cumulativeScrollYByDisplay[displayID] ?? 0
        var hist = scrollHistoryByDisplay[displayID] ?? []
        hist.append((timestamp, curY))
        if hist.count > 96 {
            hist.removeFirst(hist.count - 96)
        }
        scrollHistoryByDisplay[displayID] = hist
    }

    /// Looks up the exact cumulative scroll Y at `frameTimestamp` (when `SCStream` photographed the buffer!).
    func cumulativeScrollY(for displayID: CGDirectDisplayID, at frameTimestamp: CFTimeInterval) -> CGFloat {
        guard let hist = scrollHistoryByDisplay[displayID], !hist.isEmpty else {
            return cumulativeScrollYByDisplay[displayID] ?? 0
        }
        // Walk backwards to find the sample right at or before `frameTimestamp`.
        for i in stride(from: hist.count - 1, through: 0, by: -1) {
            if hist[i].ts <= frameTimestamp {
                return hist[i].y
            }
        }
        // Frame was photographed BEFORE the first sample in the buffer!
        return hist[0].y
    }

    func applyPixelMeasuredScroll(dy: CGFloat, in dirtyCocoa: CGRect, displayID: CGDirectDisplayID) {
        cumulativeScrollYByDisplay[displayID, default: 0] += dy
        recordScrollHistory(displayID: displayID, timestamp: CFAbsoluteTimeGetCurrent())

        func shiftPatches(_ list: inout [TrackedPatch]) {
            for i in list.indices {
                guard list[i].displayID == displayID else { continue }
                guard let (rect, _) = list[i].resolvedFrame(windowsByID: lastWindowsByID) else { continue }
                guard dirtyCocoa.contains(CGPoint(x: rect.midX, y: rect.midY)) else { continue }
                if var anchor = list[i].anchor {
                    anchor = WindowAnchor(
                        windowID: anchor.windowID,
                        offsetFromLeft: anchor.offsetFromLeft,
                        offsetFromTop: anchor.offsetFromTop - dy,
                        width: anchor.width,
                        height: anchor.height
                    )
                    list[i].anchor = anchor
                } else {
                    list[i].fallbackFrame.origin.y += dy
                }
            }
        }

        shiftPatches(&ocrPatches)
        shiftPatches(&facePatches)
        shiftPatches(&barcodePatches)
        axPatches.removeAll { patch in
            guard patch.displayID == displayID,
                  let (rect, _) = patch.resolvedFrame(windowsByID: lastWindowsByID) else { return false }
            return dirtyCocoa.contains(CGPoint(x: rect.midX, y: rect.midY))
        }

        recomposeAndRender(forceAllBackdrops: false)
    }

    // MARK: - Clustered Fast & Accurate Vision Passes

    func drainFastOCR() {
        guard isRunning, overlay.isEnabled, !isFastOCRRunning else { return }
        guard let (displayID, dirtyMask) = pendingFastMasks.first else { return }
        guard let latest = streamEngine.latestFrame(for: displayID) else {
            pendingFastMasks.removeValue(forKey: displayID)
            return
        }
        pendingFastMasks.removeValue(forKey: displayID)
        launchVisionPass(latest: latest, dirtyMask: dirtyMask, mode: .fast, forceCleanSweep: false)
    }

    func drainAccurateOCR() {
        guard isRunning, overlay.isEnabled, isAccurateModelWarm, !isAccurateOCRRunning else { return }
        guard !isActivelyDragging, !isScrollingRecently else {
            scheduleDebouncedAccurateSettlePass(delay: 0.50)
            return
        }
        guard let (displayID, dirtyMask) = pendingAccurateMasks.first else { return }
        guard let latest = streamEngine.latestFrame(for: displayID) else {
            pendingAccurateMasks.removeValue(forKey: displayID)
            return
        }
        let sweep = forceFullCleanSweepOnNextAccurate
        forceFullCleanSweepOnNextAccurate = false
        pendingAccurateMasks.removeValue(forKey: displayID)
        launchVisionPass(latest: latest, dirtyMask: dirtyMask, mode: .accurate, forceCleanSweep: sweep)
    }

    /// True settle debounce: cancels & reschedules so heavy `.accurate` OCR NEVER spins continuously
    /// while OpenCode is streaming text or a page is scrolling — runs ONCE when pixels settle!
    func scheduleDebouncedAccurateSettlePass(delay: TimeInterval) {
        accurateThrottleWorkItem?.cancel()
        guard streamEngine.isStreaming else { return }
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.accurateThrottleWorkItem = nil
                self.drainAccurateOCR()
            }
        }
        accurateThrottleWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func scheduleFullOCRPass(forceSweep: Bool = false) {
        guard isRunning, overlay.isEnabled else { return }
        if forceSweep { forceFullCleanSweepOnNextAccurate = true }
        let frames = streamEngine.allLatestFrames()
        for (displayID, _) in frames {
            pendingFastMasks[displayID] = .allDirty()
            pendingAccurateMasks[displayID] = .allDirty()
        }
        drainFastOCR()
        scheduleDebouncedAccurateSettlePass(delay: 0.35)
    }

    /// Immediately scans ONLY the frontmost active window (~10ms fast + settled accurate)
    /// whenever the user switches apps, clicks, or types, while keeping background clean tiles locked!
    func scheduleFrontWindowOCRPass() {
        guard isRunning, overlay.isEnabled, streamEngine.isStreaming else { return }
        guard let frontWin = lastSnapshots.first(where: { $0.ownerPID != selfPID }) else { return }

        let frames = streamEngine.allLatestFrames()
        for (displayID, frame) in frames where frame.displayCocoaFrame.intersects(frontWin.frame) {
            let winMask = DirtyTileMask.covering(cocoaRect: frontWin.frame, in: frame.displayCocoaFrame)
            pendingFastMasks[displayID] = (pendingFastMasks[displayID]?.union(winMask)) ?? winMask
            pendingAccurateMasks[displayID] = (pendingAccurateMasks[displayID]?.union(winMask)) ?? winMask
        }
        if (CFAbsoluteTimeGetCurrent() - lastFastOCRStartTime) >= 0.05 {
            drainFastOCR()
        }
        scheduleDebouncedAccurateSettlePass(delay: 0.75)
    }

    func startAccurateWarmupIfNeeded() {
        guard !hasStartedAccurateWarmup else { return }
        hasStartedAccurateWarmup = true
        let scanner = ocrScanner
        let pipeline = DetectionPipeline(userTerms: [], enabledCategories: [])

        warmupQueue.async { [weak self] in
            let cs = CGColorSpaceCreateDeviceRGB()
            if let ctx = CGContext(
                data: nil, width: 64, height: 32,
                bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let tiny = ctx.makeImage() {
                _ = scanner.scan(
                    cgImage: tiny,
                    displayCocoaFrame: CGRect(x: 0, y: 0, width: 64, height: 32),
                    mode: .accurate,
                    pipeline: pipeline
                )
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAccurateModelWarm = true
                if self.isRunning, self.overlay.isEnabled, self.streamEngine.isStreaming {
                    self.drainAccurateOCR()
                }
            }
        }
    }

    func launchVisionPass(
        latest: ScreenStreamEngine.LatestFrame,
        dirtyMask: DirtyTileMask,
        mode: OCRMode,
        forceCleanSweep: Bool
    ) {
        let captureTime = CFAbsoluteTimeGetCurrent()
        let rois = forceCleanSweep ? [CGRect(x: 0, y: 0, width: 1, height: 1)] : dirtyMask.compactVisionROIs()
        guard !rois.isEmpty else { return }

        if mode == .fast {
            isFastOCRRunning = true
            lastFastOCRStartTime = captureTime
        } else {
            isAccurateOCRRunning = true
        }

        let pipeline = makePipeline()
        let detectText = settings.ocrFallbackEnabled
        // Run heavier face/barcode Vision models ONLY on settled `.accurate` passes so `.fast` text passes
        // stay ultra-lean (~8ms, 98MB flat RAM, zero 135MB barcode decoder churn)!
        let allowVisualObjects = (mode == .accurate)
        let detectFaces = allowVisualObjects && settings.enabledCategories.contains(.face)
        let detectBarcodes = allowVisualObjects && settings.enabledCategories.contains(.qrCode)
        let ranFaces = detectFaces
        let ranBarcodes = detectBarcodes
        let scanner = ocrScanner
        let captureSnapshots = lastSnapshots
        let captureWindowsByID = lastWindowsByID
        // CRITICAL: Look up cumulative scroll at `latest.timestamp` (when SCStream photographed this frame,
        // NOT `now`!) so OCR never snaps gliding blurs backwards by 30–60ms of trackpad motion!
        let scrollYAtFrameCapture = cumulativeScrollY(for: latest.displayID, at: latest.timestamp)
        let targetQueue = (mode == .fast) ? fastOCRQueue : accurateOCRQueue

        targetQueue.async { [weak self] in
            var allText: [BlurRegion] = []
            var allFaces: [BlurRegion] = []
            var allBarcodes: [BlurRegion] = []
            var totalMs: Double = 0
            var unionScannedRect = CGRect.null
            var anyFull = forceCleanSweep

            for roi in rois {
                let res = scanner.scan(
                    pixelBuffer: latest.pixelBuffer,
                    displayID: latest.displayID,
                    displayCocoaFrame: latest.displayCocoaFrame,
                    roi: roi,
                    mode: mode,
                    pipeline: pipeline,
                    detectText: detectText,
                    detectFaces: detectFaces,
                    detectBarcodes: detectBarcodes
                )
                allText.append(contentsOf: res.regions)
                allFaces.append(contentsOf: res.faceRegions)
                allBarcodes.append(contentsOf: res.barcodeRegions)
                totalMs += res.durationMs
                if res.isFullDisplay { anyFull = true }
                unionScannedRect = unionScannedRect.isNull ? res.scannedCocoaRect : unionScannedRect.union(res.scannedCocoaRect)
            }

            let combinedResult = DisplayOCRResult(
                displayID: latest.displayID,
                scannedCocoaRect: unionScannedRect.isNull ? latest.displayCocoaFrame : unionScannedRect,
                isFullDisplay: anyFull,
                mode: mode,
                regions: allText,
                faceRegions: allFaces,
                barcodeRegions: allBarcodes,
                durationMs: totalMs
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                if mode == .fast {
                    self.isFastOCRRunning = false
                } else {
                    self.isAccurateOCRRunning = false
                }
                guard self.isRunning, self.overlay.isEnabled else { return }

                self.lastOCRDurationMs = combinedResult.durationMs
                let scrollDeltaDuringOCR = (self.cumulativeScrollYByDisplay[latest.displayID] ?? 0) - scrollYAtFrameCapture

                self.applyOCRResult(
                    combinedResult,
                    displayCocoaFrame: latest.displayCocoaFrame,
                    dirtyMask: dirtyMask,
                    forceCleanSweep: forceCleanSweep,
                    ranFaces: ranFaces,
                    ranBarcodes: ranBarcodes,
                    captureTime: captureTime,
                    scrollDeltaDuringOCR: scrollDeltaDuringOCR,
                    captureSnapshots: captureSnapshots,
                    captureWindowsByID: captureWindowsByID
                )

                if mode == .fast {
                    if !self.pendingFastMasks.isEmpty && !self.isActivelyDragging {
                        let nowDone = CFAbsoluteTimeGetCurrent()
                        let dt = nowDone - self.lastFastOCRStartTime
                        let activeNow = (nowDone - self.lastUserInputTime) < 0.65 || self.isScrollingRecently
                        let pendingTiles = self.pendingFastMasks.values.reduce(0) { acc, m in
                            acc + m.mask.reduce(0) { $0 + ($1 ? 1 : 0) }
                        }
                        let minFloor: CFTimeInterval = activeNow ? 0.06 : (pendingTiles <= 2 ? 0.85 : 0.22)
                        if dt >= minFloor {
                            self.drainFastOCR()
                        } else if self.microChangeDrainWorkItem == nil {
                            let item = DispatchWorkItem { [weak self] in
                                Task { @MainActor [weak self] in
                                    self?.microChangeDrainWorkItem = nil
                                    self?.drainFastOCR()
                                }
                            }
                            self.microChangeDrainWorkItem = item
                            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.02, minFloor - dt), execute: item)
                        }
                    }
                } else {
                    if !self.pendingAccurateMasks.isEmpty && !self.isActivelyDragging {
                        self.scheduleDebouncedAccurateSettlePass(delay: 0.85)
                    }
                }
            }
        }
    }

    func applyOCRResult(
        _ result: DisplayOCRResult,
        displayCocoaFrame: CGRect,
        dirtyMask: DirtyTileMask,
        forceCleanSweep: Bool,
        ranFaces: Bool,
        ranBarcodes: Bool,
        captureTime: CFTimeInterval,
        scrollDeltaDuringOCR: CGFloat,
        captureSnapshots: [WindowSnapshot],
        captureWindowsByID: [CGWindowID: WindowSnapshot]
    ) {
        if result.mode == .accurate && abs(scrollDeltaDuringOCR) > 28 {
            return
        }

        let now = CFAbsoluteTimeGetCurrent()
        let appFilter = settings.appFilterConfig
        let nonSelfSnapshots = captureSnapshots.filter { $0.ownerPID != selfPID }
        let nonSelfByID = captureWindowsByID.filter { $0.value.ownerPID != selfPID }

        func filterByAppScope(_ regions: [BlurRegion]) -> [BlurRegion] {
            guard appFilter.mode != .allExceptExcluded || !appFilter.excludedApps.isEmpty else {
                return regions
            }
            return regions.filter { region in
                let anchor = WindowRegistry.anchor(
                    for: region.frame,
                    preferredWindowID: region.windowID,
                    windowsByID: nonSelfByID,
                    orderedSnapshots: nonSelfSnapshots
                )
                if let wid = anchor?.windowID, let win = nonSelfByID[wid] {
                    return appFilter.shouldProtect(appName: win.ownerName)
                }
                return appFilter.mode == .allExceptExcluded
            }
        }

        let compensatedText = filterByAppScope(compensateScroll(result.regions, dy: scrollDeltaDuringOCR))
        let compensatedFaces = filterByAppScope(compensateScroll(result.faceRegions, dy: scrollDeltaDuringOCR))
        let compensatedBarcodes = filterByAppScope(compensateScroll(result.barcodeRegions, dy: scrollDeltaDuringOCR))

        let minNewerTimestamp: CFTimeInterval? = (result.mode == .accurate) ? captureTime : nil

        if settings.ocrFallbackEnabled {
            let textMerge = mergeScannedRegions(
                incoming: compensatedText,
                into: ocrPatches,
                displayID: result.displayID,
                displayCocoaFrame: displayCocoaFrame,
                dirtyMask: dirtyMask,
                forceCleanSweep: forceCleanSweep,
                mode: result.mode,
                preserveNewerThan: minNewerTimestamp,
                now: now,
                windowsByID: nonSelfByID,
                orderedSnapshots: nonSelfSnapshots
            )
            ocrPatches = textMerge.patches
        } else {
            ocrPatches.removeAll()
        }

        if !settings.enabledCategories.contains(.face) {
            facePatches.removeAll()
        } else if ranFaces {
            let faceMerge = mergeScannedRegions(
                incoming: compensatedFaces,
                into: facePatches,
                displayID: result.displayID,
                displayCocoaFrame: displayCocoaFrame,
                dirtyMask: dirtyMask,
                forceCleanSweep: forceCleanSweep,
                mode: result.mode,
                preserveNewerThan: minNewerTimestamp,
                now: now,
                windowsByID: nonSelfByID,
                orderedSnapshots: nonSelfSnapshots
            )
            facePatches = faceMerge.patches
        }

        if !settings.enabledCategories.contains(.qrCode) {
            barcodePatches.removeAll()
        } else if ranBarcodes {
            let barcodeMerge = mergeScannedRegions(
                incoming: compensatedBarcodes,
                into: barcodePatches,
                displayID: result.displayID,
                displayCocoaFrame: displayCocoaFrame,
                dirtyMask: dirtyMask,
                forceCleanSweep: forceCleanSweep,
                mode: result.mode,
                preserveNewerThan: minNewerTimestamp,
                now: now,
                windowsByID: nonSelfByID,
                orderedSnapshots: nonSelfSnapshots
            )
            barcodePatches = barcodeMerge.patches
        }

        recomposeAndRender(forceAllBackdrops: false)
    }

    func compensateScroll(_ regions: [BlurRegion], dy: CGFloat) -> [BlurRegion] {
        guard abs(dy) > 0.5 else { return regions }
        return regions.map { r in
            var f = r.frame
            f.origin.y += dy
            return BlurRegion(frame: f, category: r.category, source: r.source, windowID: r.windowID, displayID: r.displayID)
        }
    }

    /// Anti-jitter region merger:
    /// 1. Patches sitting on **clean tiles** (`!dirtyMask.intersects(...)`) are preserved 100% untouched!
    /// 2. Stationary patches matching within the 6pt spatial deadband **keep their exact locked coordinates**!
    /// 3. `.fast` passes NEVER drop an `.accurate`-confirmed (`isHighConfidence`) patch while stationary
    ///    (waiting for `.accurate` to verify if it actually vanished -> zero "detects more then less" flicker!).
    func mergeScannedRegions(
        incoming: [BlurRegion],
        into existing: [TrackedPatch],
        displayID: CGDirectDisplayID,
        displayCocoaFrame: CGRect,
        dirtyMask: DirtyTileMask,
        forceCleanSweep: Bool,
        mode: OCRMode,
        preserveNewerThan: CFTimeInterval?,
        now: CFTimeInterval,
        windowsByID: [CGWindowID: WindowSnapshot],
        orderedSnapshots: [WindowSnapshot]
    ) -> (patches: [TrackedPatch], assignedIDs: [(Int, UUID, Bool)]) {
        // CRITICAL REAL-TIME SCROLL STICKINESS RULE:
        // While `.scrollWheel` events are actively streaming (`isActivelyTrackpadScrolling`),
        // existing patches inside the scroll viewport are ALREADY gliding 1:1 at 120Hz with zero lag!
        // Keep ALL existing gliding patches untouched (never overwrite or yank them with async OCR!),
        // and ONLY append brand-new patches (newly scrolled-in rows at top/bottom that don't overlap existing ones)!
        if isActivelyTrackpadScrolling && !forceCleanSweep {
            var kept = existing
            var assigned: [(Int, UUID, Bool)] = []
            for (idx, region) in incoming.enumerated() {
                let snappedFrame = CoordinateSpace.snap(region.frame)
                let alreadyCovered = kept.contains { patch in
                    guard patch.displayID == displayID,
                          let (candRect, _) = patch.resolvedFrame(windowsByID: windowsByID) else { return false }
                    return rectsMatchForContinuity(candRect, snappedFrame) ||
                           candRect.insetBy(dx: -12, dy: -10).intersects(snappedFrame)
                }
                guard !alreadyCovered else { continue }
                let anchor = WindowRegistry.anchor(
                    for: snappedFrame,
                    preferredWindowID: region.windowID,
                    windowsByID: windowsByID,
                    orderedSnapshots: orderedSnapshots
                )
                let newID = UUID()
                kept.append(TrackedPatch(
                    id: newID,
                    source: region.source,
                    category: region.category,
                    anchor: anchor,
                    fallbackFrame: snappedFrame,
                    lastSeenAt: now,
                    isHighConfidence: (mode == .accurate),
                    displayID: region.displayID
                ))
                assigned.append((idx, newID, true))
            }
            return (kept, assigned)
        }

        var result: [TrackedPatch] = []
        var candidatesOnDirtyTiles: [TrackedPatch] = []

        for patch in existing {
            if patch.displayID != displayID {
                result.append(patch)
                continue
            }
            guard let (resolvedRect, _) = patch.resolvedFrame(windowsByID: windowsByID) else {
                continue
            }
            if !forceCleanSweep && !dirtyMask.intersects(cocoaRect: resolvedRect, in: displayCocoaFrame) {
                // Underlying pixels did NOT change at all -> preserve 100% locked!
                result.append(patch)
            } else {
                candidatesOnDirtyTiles.append(patch)
            }
        }

        var usedCandidateIDs = Set<UUID>()
        var assignedIDs: [(Int, UUID, Bool)] = []
        assignedIDs.reserveCapacity(incoming.count)
        let stationary = !isScrollingRecently

        for (idx, region) in incoming.enumerated() {
            let snappedFrame = CoordinateSpace.snap(region.frame)
            let anchor = WindowRegistry.anchor(
                for: snappedFrame,
                preferredWindowID: region.windowID,
                windowsByID: windowsByID,
                orderedSnapshots: orderedSnapshots
            )

            // Also check if this incoming hit is just re-detecting a patch we already preserved on a neighboring clean tile!
            if stationary, let cleanMatchIdx = result.firstIndex(where: { cleanPatch in
                guard cleanPatch.displayID == displayID, cleanPatch.anchor?.windowID == anchor?.windowID else { return false }
                guard let (cleanRect, _) = cleanPatch.resolvedFrame(windowsByID: windowsByID) else { return false }
                return BoxMerger.isWithinStationaryDeadband(existing: cleanRect, incoming: snappedFrame)
            }) {
                result[cleanMatchIdx].lastSeenAt = now
                if mode == .accurate { result[cleanMatchIdx].isHighConfidence = true }
                continue
            }

            let matchedExisting = candidatesOnDirtyTiles.first { cand in
                guard !usedCandidateIDs.contains(cand.id) else { return false }
                guard cand.anchor?.windowID == anchor?.windowID else { return false }
                guard let (candRect, _) = cand.resolvedFrame(windowsByID: windowsByID) else { return false }
                return rectsMatchForContinuity(candRect, snappedFrame)
            }

            if let matchedExisting,
               let (candRect, _) = matchedExisting.resolvedFrame(windowsByID: windowsByID) {
                usedCandidateIDs.insert(matchedExisting.id)

                // SPATIAL DEADBAND LOCK: if stationary and within 6pt deadband, keep exact locked coordinates!
                if stationary && BoxMerger.isWithinStationaryDeadband(existing: candRect, incoming: snappedFrame) {
                    var locked = matchedExisting
                    locked.lastSeenAt = now
                    if mode == .accurate { locked.isHighConfidence = true }
                    result.append(locked)
                    assignedIDs.append((idx, locked.id, false))
                    continue
                }

                result.append(TrackedPatch(
                    id: matchedExisting.id,
                    source: region.source,
                    category: region.category,
                    anchor: anchor,
                    fallbackFrame: snappedFrame,
                    scrollOffsetX: 0,
                    scrollOffsetY: 0,
                    lastSeenAt: now,
                    isHighConfidence: matchedExisting.isHighConfidence || (mode == .accurate),
                    displayID: region.displayID
                ))
                assignedIDs.append((idx, matchedExisting.id, true))
            } else {
                let newID = UUID()
                result.append(TrackedPatch(
                    id: newID,
                    source: region.source,
                    category: region.category,
                    anchor: anchor,
                    fallbackFrame: snappedFrame,
                    scrollOffsetX: 0,
                    scrollOffsetY: 0,
                    lastSeenAt: now,
                    isHighConfidence: (mode == .accurate),
                    displayID: region.displayID
                ))
                assignedIDs.append((idx, newID, true))
            }
        }

        for cand in candidatesOnDirtyTiles where !usedCandidateIDs.contains(cand.id) {
            if let cutoff = preserveNewerThan, cand.lastSeenAt > cutoff {
                result.append(cand)
            } else if mode == .fast && cand.isHighConfidence && stationary && incoming.isEmpty && (now - cand.lastSeenAt) < 0.9 {
                // Only preserve an `.accurate`-confirmed patch across a `.fast` scan if zero replacement hits
                // appeared (e.g. 1 noisy blink frame) — NEVER hold old positions when fields moved/reflowed!
                result.append(cand)
            }
        }

        return (result, assignedIDs)
    }

}
