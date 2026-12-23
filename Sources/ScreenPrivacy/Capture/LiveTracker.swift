import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

struct AppProtectionStat: Sendable, Equatable, Identifiable {
    let appName: String
    let count: Int
    var id: String { appName }
}

/// Live telemetry snapshot published to the Settings popover.
struct LiveTelemetry: Sendable, Equatable {
    let activePatches: Int
    let axPatchCount: Int
    let ocrPatchCount: Int
    let customAreaCount: Int
    let isHighRefresh: Bool
    let targetFPS: Int
    let isStreamingOCR: Bool
    let lastOCRMs: Double
    let protectedApps: [AppProtectionStat]
}

extension Notification.Name {
    static let liveTelemetryUpdated = Notification.Name("ScreenPrivacy.liveTelemetryUpdated")
    static let screenRecordingPermissionGranted = Notification.Name("ScreenPrivacy.screenRecordingPermissionGranted")
}

/// Real-time privacy engine with rock-solid anti-jitter stabilization:
/// - Tile-exact dirty mask invalidation: patches & textures sitting on unchanged tiles NEVER re-detect, shift, or shimmer.
/// - Spatial deadband hysteresis: minor 1–6pt differences between `.fast`, `.accurate`, and `AX` keep existing frames locked.
/// - High-confidence retention: `.fast` scans never wipe `.accurate`-confirmed hits on clean/unsettled tiles.
/// - Selective GPU texture rendering: Metal blur/pixelate crops only render for new, moved, or pixel-changed patches.
/// - Transitive same-line neighbor merging (`[Alex]` + `[Rivera]` -> one seamless smooth pill).
/// - 120Hz `CGSGetWindowBounds` window-drag tracking + exact 2D foreground window occlusion subtraction.
@MainActor
final class LiveTracker: NSObject {
    private let scanner: AccessibilityScanner
    private let ocrScanner = OCRScanner()
    private let streamEngine = ScreenStreamEngine()
    private let backdropRenderer = ScreenBackdropRenderer()
    private let overlay: OverlayManager
    private let settings: SettingsStore

    private let selfPID = ProcessInfo.processInfo.processIdentifier

    // Independent parallel execution queues
    private let windowQueue = DispatchQueue(label: "com.markus.screenprivacy.windows", qos: .userInteractive)
    private let axQueue = DispatchQueue(label: "com.markus.screenprivacy.ax", qos: .userInitiated)
    private let fastOCRQueue = DispatchQueue(label: "com.markus.screenprivacy.ocr.fast", qos: .userInteractive)
    private let accurateOCRQueue = DispatchQueue(label: "com.markus.screenprivacy.ocr.accurate", qos: .userInitiated)
    private let warmupQueue = DispatchQueue(label: "com.markus.screenprivacy.warmup", qos: .utility)
    private let renderQueue = DispatchQueue(label: "com.markus.screenprivacy.metal", qos: .userInitiated)

    private var isAccurateModelWarm = false
    private var hasStartedAccurateWarmup = false

    // Display-synced 120Hz / 12Hz adaptive loop
    private var displayLink: CADisplayLink?
    private var maxScreenFPS: Int = 60
    private var highRefreshUntil: CFTimeInterval = 0
    private var isCurrentlyHighRefresh = false

    // Timers & non-starving schedulers
    private var fullAXTimer: Timer?
    private var accurateThrottleWorkItem: DispatchWorkItem?
    private var microChangeDrainWorkItem: DispatchWorkItem?
    private var keystrokeOCRWorkItem: DispatchWorkItem?
    private var axDebounceWorkItem: DispatchWorkItem?
    private var telemetryTimer: Timer?
    private var permissionRecoveryTimer: Timer?

    // Separate patch stores
    private var axPatches: [TrackedPatch] = []
    private var addressBarPatches: [TrackedPatch] = []
    private var ocrPatches: [TrackedPatch] = []
    private var facePatches: [TrackedPatch] = []
    private var barcodePatches: [TrackedPatch] = []
    private var customPatches: [TrackedPatch] = []

    private var testPatch: RenderPatch?
    private var testPatchClearWorkItem: DispatchWorkItem?

    // Window snapshot & texture cache state
    private var lastSnapshots: [WindowSnapshot] = []
    private var lastWindowsByID: [CGWindowID: WindowSnapshot] = [:]
    private var lastRenderPatches: [RenderPatch] = []
    /// Tracks which pieceKeys already have a sharp, locked Metal texture at their exact frame so stationary patches never shimmer!
    private var renderedFrameByPieceKey: [String: CGRect] = [:]
    private var lastRenderedStyle: BlurStyle?
    private var lastRenderedIntensity: Double = -1
    private var lastTopologyRefreshTime: CFTimeInterval = 0
    private var isTopologyRefreshInFlight = false

    // Hover-to-Reveal (Peek) state
    private var hoveredPatchID: UUID?
    private var hoverStartTime: CFTimeInterval = 0
    private var hoverLastInsideTime: CFTimeInterval = 0
    private var revealedPatchID: UUID?
    private var revealedRectAnchor: CGRect?

    // Interaction / scroll / drag state
    private var isLeftMouseDown = false
    private var lastDragEventTime: CFTimeInterval = 0
    private var lastWindowMoveTime: CFTimeInterval = 0
    private var lastScrollEventTime: CFTimeInterval = 0
    private var scrollSettleWorkItem: DispatchWorkItem?
    private var activeScrollWindowID: CGWindowID?
    private var activeScrollViewportRect: CGRect?
    private var isResolvingScrollViewport = false
    private var cumulativeScrollYByDisplay: [CGDirectDisplayID: CGFloat] = [:]
    /// Timestamped ring buffer of cumulative scroll Y per display so `SCStream` frames photographed
    /// 20–50ms earlier are compensated by the exact scroll delta since `frame.timestamp`!
    private var scrollHistoryByDisplay: [CGDirectDisplayID: [(ts: CFTimeInterval, y: CGFloat)]] = [:]

    // Flight guards
    private var isFrontAXScanning = false
    private var isFullAXScanning = false
    private var needsFollowUpFullAXScan = false
    private var isFastOCRRunning = false
    private var isAccurateOCRRunning = false
    private var isBackdropRendering = false
    private var pendingBackdropDirtyMasks: [CGDirectDisplayID: DirtyTileMask] = [:]
    private var forceAllBackdropRerender = false

    // Per-tile dirty mask accumulators for fast (~12ms) vs accurate (~60ms) passes
    private var pendingFastMasks: [CGDirectDisplayID: DirtyTileMask] = [:]
    private var pendingAccurateMasks: [CGDirectDisplayID: DirtyTileMask] = [:]
    private var forceFullCleanSweepOnNextAccurate = false
    private var lastFastOCRStartTime: CFTimeInterval = 0
    /// 4-token instant burst bucket (refills at 5.0 tokens/sec): gives 0ms instant real-time response
    /// on fresh changes while capping sustained passive background streaming to < 5% CPU!
    private var fastOCRTokenBucket: Double = 4.0
    private var lastTokenRefillTime: CFTimeInterval = CFAbsoluteTimeGetCurrent()
    private var lastFrontAXCompleteTime: CFTimeInterval = 0
    private var lastUserInputTime: CFTimeInterval = 0
    private var lastBoundsCheckTime: CFTimeInterval = 0
    private var lastBackdropRenderTime: CFTimeInterval = 0
    private var lastOCRDurationMs: Double = 0
    private var isRunning = false

    // Global event monitors & AXObserver
    private var globalMonitor: Any?
    private var axObserver: AXObserver?
    private var observedPID: pid_t = 0

    private var isActivelyDragging: Bool {
        isLeftMouseDown && (CFAbsoluteTimeGetCurrent() - lastDragEventTime) < 0.14
    }

    private var isScrollingRecently: Bool {
        (CFAbsoluteTimeGetCurrent() - lastScrollEventTime) < 0.30
    }

    /// True while trackpad/mouse `.scrollWheel` events are actively streaming (fingers or momentum).
    private var isActivelyTrackpadScrolling: Bool {
        (CFAbsoluteTimeGetCurrent() - lastScrollEventTime) < 0.14
    }

    init(
        scanner: AccessibilityScanner,
        overlay: OverlayManager,
        settings: SettingsStore
    ) {
        self.scanner = scanner
        self.overlay = overlay
        self.settings = settings
        super.init()

        setupWorkspaceNotifications()
        setupStreamCallbacks()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onScreenRecordingGranted),
            name: .screenRecordingPermissionGranted,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(onBrowserBridgeChanged),
            name: .browserBridgeStatusChanged,
            object: nil
        )

        overlay.onScreensChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleScreensChanged()
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        stop()
        isRunning = true

        let initialSnaps = WindowRegistry.captureSnapshots(excludingWindowIDs: overlay.overlayWindowIDs)
        applyTopology(initialSnaps)

        startDisplayLink()
        bumpHighRefreshRate(duration: 1.5)
        setupGlobalInteractionMonitor()

        if let front = NSWorkspace.shared.frontmostApplication {
            attachAXObserver(to: front.processIdentifier)
        }

        fullAXTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scheduleFullAXScan()
            }
        }
        if let fullAXTimer { RunLoop.main.add(fullAXTimer, forMode: .common) }

        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.publishTelemetry()
            }
        }
        if let telemetryTimer { RunLoop.main.add(telemetryTimer, forMode: .common) }

        permissionRecoveryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkAndStartStreamIfAuthorized()
            }
        }
        if let permissionRecoveryTimer { RunLoop.main.add(permissionRecoveryTimer, forMode: .common) }

        checkAndStartStreamIfAuthorized()
        scheduleFullAXScan()
        publishTelemetry()
    }

    func stop() {
        isRunning = false

        displayLink?.invalidate()
        displayLink = nil
        fullAXTimer?.invalidate()
        fullAXTimer = nil
        telemetryTimer?.invalidate()
        telemetryTimer = nil
        permissionRecoveryTimer?.invalidate()
        permissionRecoveryTimer = nil

        accurateThrottleWorkItem?.cancel()
        accurateThrottleWorkItem = nil
        microChangeDrainWorkItem?.cancel()
        microChangeDrainWorkItem = nil
        scrollSettleWorkItem?.cancel()
        scrollSettleWorkItem = nil
        keystrokeOCRWorkItem?.cancel()
        keystrokeOCRWorkItem = nil
        axDebounceWorkItem?.cancel()
        axDebounceWorkItem = nil
        testPatchClearWorkItem?.cancel()
        testPatchClearWorkItem = nil

        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        detachAXObserver()

        axPatches.removeAll()
        addressBarPatches.removeAll()
        ocrPatches.removeAll()
        facePatches.removeAll()
        barcodePatches.removeAll()
        testPatch = nil
        pendingFastMasks.removeAll()
        pendingAccurateMasks.removeAll()
        pendingBackdropDirtyMasks.removeAll()
        renderedFrameByPieceKey.removeAll()
        cumulativeScrollYByDisplay.removeAll()
        scrollHistoryByDisplay.removeAll()
        activeScrollWindowID = nil
        activeScrollViewportRect = nil
        isResolvingScrollViewport = false
        lastSnapshots.removeAll()
        lastWindowsByID.removeAll()
        lastRenderPatches.removeAll()
        clearHoverState()

        Task { @MainActor [weak self] in
            await self?.streamEngine.stop()
        }

        publishTelemetry()
    }

    // MARK: - Window-Locked Custom Blur Areas (`⌘⇧B`)

    func addCustomBlurArea(rect: CGRect, displayID: CGDirectDisplayID) {
        let snapped = CoordinateSpace.snap(rect)
        let excludedIDs = overlay.overlayWindowIDs
        let freshSnaps = WindowRegistry.captureSnapshots(excludingWindowIDs: excludedIDs)
        applyTopology(freshSnaps)

        let nonSelfSnaps = freshSnaps.filter { $0.ownerPID != selfPID }
        let nonSelfByID = lastWindowsByID.filter { $0.value.ownerPID != selfPID }
        let anchor = WindowRegistry.anchor(
            for: snapped,
            preferredWindowID: nil,
            windowsByID: nonSelfByID,
            orderedSnapshots: nonSelfSnaps
        )

        customPatches.append(TrackedPatch(
            id: UUID(),
            source: .ocr,
            category: .customArea,
            anchor: anchor,
            fallbackFrame: snapped,
            lastSeenAt: CFAbsoluteTimeGetCurrent(),
            isHighConfidence: true,
            displayID: displayID
        ))
        bumpHighRefreshRate(duration: 0.8)
        recomposeAndRender(forceAllBackdrops: false)
        publishTelemetry()
    }

    func clearCustomBlurAreas() {
        guard !customPatches.isEmpty else { return }
        customPatches.removeAll()
        recomposeAndRender(forceAllBackdrops: false)
        publishTelemetry()
    }

    // MARK: - Stream & Rescan Control

    @objc private func onScreenRecordingGranted() {
        checkAndStartStreamIfAuthorized(forceTry: true)
    }

    @objc private func onBrowserBridgeChanged() {
        recomposeAndRender(forceAllBackdrops: false)
        publishTelemetry()
    }

    private var needsVisualStream: Bool {
        settings.ocrFallbackEnabled
            || settings.enabledCategories.contains(.face)
            || settings.enabledCategories.contains(.qrCode)
            || settings.blurStyle == .pixelate
    }

    private func checkAndStartStreamIfAuthorized(forceTry: Bool = false) {
        guard isRunning, overlay.isEnabled, needsVisualStream else { return }
        guard !streamEngine.isStreaming else { return }
        guard forceTry || streamEngine.isAuthorized else { return }

        startAccurateWarmupIfNeeded()
        Task { @MainActor [weak self] in
            guard let self, self.isRunning, !self.streamEngine.isStreaming else { return }
            await self.streamEngine.start(promptIfNeeded: forceTry)
            if self.streamEngine.isStreaming {
                self.scheduleFullOCRPass(forceSweep: true)
            }
        }
    }

    func performFullRescan() {
        guard isRunning, overlay.isEnabled else { return }
        bumpHighRefreshRate(duration: 1.0)
        requestBackgroundTopologyRefresh(force: true)

        let enabled = settings.effectiveEnabledCategories
        let appFilter = settings.appFilterConfig
        func isPatchExcludedByAppFilter(_ patch: TrackedPatch) -> Bool {
            if let wid = patch.anchor?.windowID, let win = lastWindowsByID[wid] {
                return !appFilter.shouldProtect(appName: win.ownerName)
            }
            return appFilter.mode != .allExceptExcluded
        }
        axPatches.removeAll { !enabled.contains($0.category) || isPatchExcludedByAppFilter($0) }
        if !settings.hideBrowserAddressBar {
            addressBarPatches.removeAll()
        } else {
            addressBarPatches.removeAll { isPatchExcludedByAppFilter($0) }
        }
        ocrPatches.removeAll { !enabled.contains($0.category) || isPatchExcludedByAppFilter($0) }
        if !settings.ocrFallbackEnabled { ocrPatches.removeAll() }
        if !enabled.contains(.face) { facePatches.removeAll() }
        else { facePatches.removeAll { isPatchExcludedByAppFilter($0) } }
        if !enabled.contains(.qrCode) { barcodePatches.removeAll() }
        else { barcodePatches.removeAll { isPatchExcludedByAppFilter($0) } }

        // Check if style/intensity changed so backdrops re-render cleanly.
        let appearanceChanged = (lastRenderedStyle != settings.blurStyle)
            || (abs(lastRenderedIntensity - settings.blurIntensity) > 0.1)

        if needsVisualStream && !streamEngine.isStreaming {
            checkAndStartStreamIfAuthorized()
        } else if streamEngine.isStreaming {
            streamEngine.invalidateDiffState()
            scheduleFullOCRPass(forceSweep: true)
        }

        if isFullAXScanning {
            needsFollowUpFullAXScan = true
        }
        scheduleFullAXScan()
        recomposeAndRender(forceAllBackdrops: appearanceChanged)
        publishTelemetry()
    }

    func showTestPatch(duration: TimeInterval = 3.0) {
        guard let screen = NSScreen.main else { return }
        let f = screen.frame
        let box = CoordinateSpace.snap(CGRect(x: f.midX - 220, y: f.midY - 45, width: 440, height: 90))
        let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
        testPatch = RenderPatch(
            id: UUID(),
            pieceKey: "test-patch",
            frame: box,
            category: .userTerm,
            displayID: displayID
        )
        recomposeAndRender(forceAllBackdrops: false)

        testPatchClearWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.testPatch = nil
                self?.recomposeAndRender(forceAllBackdrops: false)
            }
        }
        testPatchClearWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    // MARK: - 120Hz / 12Hz Adaptive CADisplayLink

    private func startDisplayLink() {
        displayLink?.invalidate()
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        maxScreenFPS = max(60, screen.maximumFramesPerSecond)

        let link = screen.displayLink(target: self, selector: #selector(onDisplayLinkTick))
        let maxF = Float(maxScreenFPS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: maxF, preferred: maxF)
        isCurrentlyHighRefresh = true
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func bumpHighRefreshRate(duration: CFTimeInterval = 0.75) {
        highRefreshUntil = max(highRefreshUntil, CFAbsoluteTimeGetCurrent() + duration)
        if !isCurrentlyHighRefresh, let link = displayLink {
            let maxF = Float(maxScreenFPS)
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: maxF, preferred: maxF)
            isCurrentlyHighRefresh = true
        }
    }

    @objc private func onDisplayLinkTick() {
        guard isRunning, overlay.isEnabled else { return }
        let now = CFAbsoluteTimeGetCurrent()

        var needsRecompose = (hoveredPatchID != nil)
        // Only poll CGSGetWindowBounds at 120Hz when mouse button is down (window drag/resize) or a window
        // moved within the last 0.30s — hovering the cursor (`mouseMoved`) does ZERO WindowServer bounds IPC!
        let needsFastBounds = isLeftMouseDown || (now - lastWindowMoveTime) < 0.30
        if needsFastBounds || (now - lastBoundsCheckTime) >= 0.08 {
            lastBoundsCheckTime = now
            let (updatedSnaps, anyMoved, anyResized) = WindowRegistry.fastRefreshBounds(of: lastSnapshots)
            if anyMoved || anyResized {
                lastWindowMoveTime = now
                applyTopology(updatedSnaps)
                bumpHighRefreshRate(duration: 0.65)
                needsRecompose = true
            }
            if anyResized {
                scheduleDebouncedFrontAXScan(delay: 0.04)
                scheduleFullOCRPass(forceSweep: true)
            }
        }

        let topologyInterval: CFTimeInterval = needsFastBounds ? 0.08 : 0.60
        if (now - lastTopologyRefreshTime) >= topologyInterval {
            requestBackgroundTopologyRefresh(force: false)
        }

        if needsRecompose {
            recomposeAndRender(forceAllBackdrops: false)
        }

        let isHoverCharging = (hoveredPatchID != nil && revealedPatchID == nil)
        if isCurrentlyHighRefresh && now > highRefreshUntil && !isHoverCharging && !isLeftMouseDown {
            displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 12, maximum: 16, preferred: 15)
            isCurrentlyHighRefresh = false
        }
    }

    private func requestBackgroundTopologyRefresh(force: Bool) {
        if isTopologyRefreshInFlight && !force { return }
        isTopologyRefreshInFlight = true
        lastTopologyRefreshTime = CFAbsoluteTimeGetCurrent()
        let excludedIDs = overlay.overlayWindowIDs

        windowQueue.async { [weak self] in
            let snaps = WindowRegistry.captureSnapshots(excludingWindowIDs: excludedIDs)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTopologyRefreshInFlight = false
                guard self.isRunning else { return }

                let topologyChanged = self.didTopologyChange(from: self.lastSnapshots, to: snaps)
                self.applyTopology(snaps)
                if topologyChanged {
                    self.bumpHighRefreshRate(duration: 0.65)
                    self.recomposeAndRender(forceAllBackdrops: false)
                    if self.settings.hideBrowserAddressBar {
                        let appFilter = self.settings.appFilterConfig
                        let trackedBrowserIDs = Set(self.addressBarPatches.compactMap { $0.anchor?.windowID })
                        let hasUntrackedBrowser = snaps.contains { snap in
                            snap.ownerPID != self.selfPID
                                && AccessibilityScanner.isBrowserApp(ownerName: snap.ownerName)
                                && appFilter.shouldProtect(appName: snap.ownerName)
                                && !WindowRegistry.isWindowCompletelyOccluded(snap, in: snaps)
                                && !trackedBrowserIDs.contains(snap.windowID)
                        }
                        if hasUntrackedBrowser {
                            self.scheduleFullAXScan()
                        }
                    }
                }
            }
        }
    }

    private func applyTopology(_ snaps: [WindowSnapshot]) {
        lastSnapshots = snaps
        var byID: [CGWindowID: WindowSnapshot] = [:]
        byID.reserveCapacity(snaps.count)
        for s in snaps { byID[s.windowID] = s }
        lastWindowsByID = byID
    }

    private func didTopologyChange(from old: [WindowSnapshot], to new: [WindowSnapshot]) -> Bool {
        if old.count != new.count { return true }
        for i in old.indices {
            if old[i].windowID != new[i].windowID || old[i].zIndex != new[i].zIndex {
                return true
            }
        }
        return false
    }

    // MARK: - Stabilized Neighbor Merging, Occlusion Subtraction & Selective Backdrop Rendering

    private func recomposeAndRender(forceAllBackdrops: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let enabled = settings.effectiveEnabledCategories
        let appFilter = settings.appFilterConfig
        overlay.expectsLiveBackdrop = false
        let bridgedBrowsers = LocalBridgeServer.shared.domProtectedBrowsers
        // Only hand off the SINGLE frontmost focused window of a DOM-protected browser
        // so secondary browser windows, popups, and other apps always get instant macOS redaction!
        let frontBridgedWindowID: CGWindowID? = lastSnapshots
            .first(where: { $0.ownerPID != selfPID })
            .flatMap { bridgedBrowsers.contains($0.ownerName) ? $0.windowID : nil }

        // Put ground-truth AX patches FIRST so once Accessibility locks onto a native text field in 4ms,
        // Vision OCR arriving 20ms later within the 6pt deadband NEVER shifts that field's edges!
        var rawItems: [(id: UUID, rect: CGRect, owner: WindowSnapshot?, category: SensitiveCategory, displayID: CGDirectDisplayID)] = []
        let autoPatches = axPatches + (settings.ocrFallbackEnabled ? ocrPatches : []) + facePatches + barcodePatches
        rawItems.reserveCapacity(autoPatches.count + addressBarPatches.count + customPatches.count)

        var coveredAddressBarsByWindow: [CGWindowID: [CGRect]] = [:]
        if settings.hideBrowserAddressBar {
            for patch in addressBarPatches {
                guard let (rect, ownerWin) = patch.resolvedFrame(windowsByID: lastWindowsByID) else { continue }
                guard let win = ownerWin, appFilter.shouldProtect(appName: win.ownerName) else { continue }
                let snapped = CoordinateSpace.snap(rect)
                coveredAddressBarsByWindow[win.windowID, default: []].append(snapped)
                rawItems.append((patch.id, snapped, win, .browserAddressBar, patch.displayID))
            }
        }

        for patch in autoPatches where enabled.contains(patch.category) {
            guard let (resolvedRect, ownerWin) = patch.resolvedFrame(windowsByID: lastWindowsByID) else { continue }
            if let win = ownerWin {
                guard appFilter.shouldProtect(appName: win.ownerName) else { continue }
            } else if appFilter.mode != .allExceptExcluded {
                continue
            }
            var rect = resolvedRect
            if !patch.category.isVisualBlock,
               let win = ownerWin,
               win.windowID == frontBridgedWindowID,
               rect.maxY < (win.frame.maxY - 88) {
                continue
            }
            // Skip redundant OCR/AX text hits sitting inside an already-masked browser URL address bar!
            if !patch.category.isVisualBlock,
               let wid = ownerWin?.windowID,
               let addrRects = coveredAddressBarsByWindow[wid] {
                let center = CGPoint(x: rect.midX, y: rect.midY)
                if addrRects.contains(where: { $0.insetBy(dx: -8, dy: -6).contains(center) }) {
                    continue
                }
            }
            // While actively scrolling a sub-pane (e.g. MoneyMoney table or split view),
            // clip patches inside that scroll pane cleanly against the pane's header/sidebar borders!
            if isScrollingRecently,
               let scrollWID = activeScrollWindowID,
               let viewport = activeScrollViewportRect,
               ownerWin?.windowID == scrollWID,
               rect.intersects(viewport),
               rect.minX >= viewport.minX - 16,
               rect.maxX <= viewport.maxX + 16 {
                let clipped = rect.intersection(viewport)
                guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { continue }
                rect = clipped
            }
            rawItems.append((patch.id, CoordinateSpace.snap(rect), ownerWin, patch.category, patch.displayID))
        }
        for patch in customPatches {
            guard let (rect, ownerWin) = patch.resolvedFrame(windowsByID: lastWindowsByID) else { continue }
            rawItems.append((patch.id, CoordinateSpace.snap(rect), ownerWin, .customArea, patch.displayID))
        }

        // Transitive same-line neighbor merging with deadband lock:
        // - If `item.rect` is within the 6pt deadband of `next[idx].rect` (duplicate AX vs OCR hit on same word),
        //   keep `next[idx].rect` 100% locked instead of union-growing/shrinking!
        // - If `item.rect` extends horizontally (neighboring word like `[Alex]` + `[Rivera]`), smoothly union them!
        var mergedLogical = rawItems
        if mergedLogical.count >= 2 {
            var didMerge = true
            while didMerge {
                didMerge = false
                var next: [(id: UUID, rect: CGRect, owner: WindowSnapshot?, category: SensitiveCategory, displayID: CGDirectDisplayID)] = []
                next.reserveCapacity(mergedLogical.count)

                for item in mergedLogical {
                    if let idx = next.firstIndex(where: { existing in
                        guard existing.owner?.windowID == item.owner?.windowID && existing.displayID == item.displayID else {
                            return false
                        }
                        if existing.category == .customArea || item.category == .customArea
                            || existing.category == .browserAddressBar || item.category == .browserAddressBar {
                            return false
                        }
                        if existing.category.isVisualBlock || item.category.isVisualBlock {
                            return existing.category == item.category &&
                                BoxMerger.shouldMergeVisualRects(existing.rect, item.rect)
                        }
                        return BoxMerger.shouldMergeTextRects(existing.rect, item.rect)
                    }) {
                        if !BoxMerger.isWithinStationaryDeadband(existing: next[idx].rect, incoming: item.rect) {
                            next[idx].rect = CoordinateSpace.snap(next[idx].rect.union(item.rect))
                        }
                        didMerge = true
                    } else {
                        next.append(item)
                    }
                }
                mergedLogical = next
            }
        }

        struct LogicalVisible {
            let id: UUID
            let pieces: [CGRect]
            let unionRect: CGRect
            let category: SensitiveCategory
            let displayID: CGDirectDisplayID
        }

        var visibleLogical: [LogicalVisible] = []
        visibleLogical.reserveCapacity(mergedLogical.count + (testPatch == nil ? 0 : 1))

        for item in mergedLogical {
            let pieces = WindowRegistry.visiblePieces(
                for: item.rect,
                ownerWindow: item.owner,
                orderedSnapshots: lastSnapshots
            ).map { CoordinateSpace.snap($0) }
            guard !pieces.isEmpty else { continue }
            var u = pieces[0]
            for p in pieces.dropFirst() { u = u.union(p) }
            visibleLogical.append(LogicalVisible(
                id: item.id,
                pieces: pieces,
                unionRect: u,
                category: item.category,
                displayID: item.displayID
            ))
        }

        if let testPatch {
            visibleLogical.append(LogicalVisible(
                id: testPatch.id,
                pieces: [testPatch.frame],
                unionRect: testPatch.frame,
                category: testPatch.category,
                displayID: testPatch.displayID
            ))
        }

        let hoverResult = updateHoverState(
            now: now,
            candidates: visibleLogical.map { ($0.id, $0.pieces, $0.unionRect) }
        )

        var renderPatches: [RenderPatch] = []
        renderPatches.reserveCapacity(visibleLogical.count)
        var activePieceKeys = Set<String>()

        let stationaryWindow = !isScrollingRecently && (now - lastWindowMoveTime) > 0.15
        let prevByKey: [String: CGRect] = stationaryWindow
            ? Dictionary(uniqueKeysWithValues: lastRenderPatches.map { ($0.pieceKey, $0.frame) })
            : [:]

        for logical in visibleLogical {
            let progress: CGFloat
            let revealed: Bool
            if hoverResult.hoveredID == logical.id {
                progress = hoverResult.progress
                revealed = hoverResult.isRevealed
            } else {
                progress = 0
                revealed = false
            }

            for (idx, var pieceRect) in logical.pieces.enumerated() {
                let key = (logical.pieces.count == 1)
                    ? logical.id.uuidString
                    : "\(logical.id.uuidString)#\(idx)"
                // Output-stage deadband lock: prevent 1–4pt sub-box edge jitter on stationary windows!
                if let prevFrame = prevByKey[key],
                   abs(prevFrame.minX - pieceRect.minX) <= 4.5,
                   abs(prevFrame.maxX - pieceRect.maxX) <= 5.5,
                   abs(prevFrame.minY - pieceRect.minY) <= 4.0,
                   abs(prevFrame.maxY - pieceRect.maxY) <= 4.0 {
                    pieceRect = prevFrame
                }
                activePieceKeys.insert(key)
                renderPatches.append(RenderPatch(
                    id: logical.id,
                    pieceKey: key,
                    frame: pieceRect,
                    category: logical.category,
                    displayID: logical.displayID,
                    hoverProgress: progress,
                    isRevealed: revealed
                ))
            }
        }

        // Prune texture cache entries for removed pieces.
        if renderedFrameByPieceKey.count > activePieceKeys.count {
            renderedFrameByPieceKey = renderedFrameByPieceKey.filter { activePieceKeys.contains($0.key) }
        }

        let changed = (renderPatches != lastRenderPatches)
        if changed {
            lastRenderPatches = renderPatches
            overlay.update(patches: renderPatches)
        }

        if forceAllBackdrops {
            renderedFrameByPieceKey.removeAll()
            scheduleSelectiveBackdropRender(dirtyMasks: [:], forceAll: true)
        } else if changed && !isActivelyDragging {
            // Only render textures for brand-new or moved/resized patches (existing stationary patches stay 100% frozen!).
            scheduleSelectiveBackdropRender(dirtyMasks: [:], forceAll: false)
        }
    }

    // MARK: - Hover-to-Reveal State Machine

    private func clearHoverState() {
        hoveredPatchID = nil
        revealedPatchID = nil
        revealedRectAnchor = nil
        hoverStartTime = 0
        hoverLastInsideTime = 0
    }

    private func updateHoverState(
        now: CFTimeInterval,
        candidates: [(id: UUID, pieces: [CGRect], unionRect: CGRect)]
    ) -> (hoveredID: UUID?, progress: CGFloat, isRevealed: Bool) {
        guard settings.hoverRevealEnabled, !isLeftMouseDown else {
            if hoveredPatchID != nil || revealedPatchID != nil {
                clearHoverState()
            }
            return (nil, 0, false)
        }

        let mouse = NSEvent.mouseLocation
        let hit = candidates.first { item in
            item.pieces.contains { $0.insetBy(dx: -3, dy: -3).contains(mouse) }
        }

        guard let hit else {
            if hoveredPatchID != nil && (now - hoverLastInsideTime) < 0.08 {
                let delay = max(0.1, settings.hoverRevealDelay)
                let progress = CGFloat(min(1.0, (now - hoverStartTime) / delay))
                let isRev = (revealedPatchID == hoveredPatchID) || progress >= 1.0
                return (hoveredPatchID, progress, isRev)
            }
            clearHoverState()
            return (nil, 0, false)
        }

        hoverLastInsideTime = now
        let delay = max(0.1, settings.hoverRevealDelay)

        if hoveredPatchID != hit.id {
            if revealedPatchID != nil,
               let anchor = revealedRectAnchor,
               anchor.insetBy(dx: -10, dy: -10).contains(mouse) {
                hoveredPatchID = hit.id
                revealedPatchID = hit.id
                revealedRectAnchor = hit.unionRect
                hoverStartTime = now - delay
                return (hit.id, 1.0, true)
            }

            hoveredPatchID = hit.id
            revealedPatchID = nil
            revealedRectAnchor = nil
            hoverStartTime = now
            bumpHighRefreshRate(duration: delay + 0.3)
            return (hit.id, 0.02, false)
        }

        let elapsed = now - hoverStartTime
        let progress = CGFloat(min(1.0, max(0.0, elapsed / delay)))
        if elapsed >= delay {
            revealedPatchID = hit.id
            revealedRectAnchor = hit.unionRect
            return (hit.id, 1.0, true)
        }

        bumpHighRefreshRate(duration: 0.25)
        return (hit.id, progress, false)
    }

    // MARK: - 60fps SCStream + Tile-Exact Anti-Jitter OCR

    private func setupStreamCallbacks() {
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

    private func handleStreamFrame(_ captured: CapturedDisplayFrame) {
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

    private func recordScrollHistory(displayID: CGDirectDisplayID, timestamp: CFTimeInterval) {
        let curY = cumulativeScrollYByDisplay[displayID] ?? 0
        var hist = scrollHistoryByDisplay[displayID] ?? []
        hist.append((timestamp, curY))
        if hist.count > 96 {
            hist.removeFirst(hist.count - 96)
        }
        scrollHistoryByDisplay[displayID] = hist
    }

    /// Looks up the exact cumulative scroll Y at `frameTimestamp` (when `SCStream` photographed the buffer!).
    private func cumulativeScrollY(for displayID: CGDirectDisplayID, at frameTimestamp: CFTimeInterval) -> CGFloat {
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

    private func applyPixelMeasuredScroll(dy: CGFloat, in dirtyCocoa: CGRect, displayID: CGDirectDisplayID) {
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

    private func drainFastOCR() {
        guard isRunning, overlay.isEnabled, !isFastOCRRunning else { return }
        guard let (displayID, dirtyMask) = pendingFastMasks.first else { return }
        guard let latest = streamEngine.latestFrame(for: displayID) else {
            pendingFastMasks.removeValue(forKey: displayID)
            return
        }
        pendingFastMasks.removeValue(forKey: displayID)
        launchVisionPass(latest: latest, dirtyMask: dirtyMask, mode: .fast, forceCleanSweep: false)
    }

    private func drainAccurateOCR() {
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
    private func scheduleDebouncedAccurateSettlePass(delay: TimeInterval) {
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

    private func scheduleFullOCRPass(forceSweep: Bool = false) {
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
    private func scheduleFrontWindowOCRPass() {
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

    private func startAccurateWarmupIfNeeded() {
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

    private func launchVisionPass(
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

    private func applyOCRResult(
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

    private func compensateScroll(_ regions: [BlurRegion], dy: CGFloat) -> [BlurRegion] {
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
    private func mergeScannedRegions(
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

    // MARK: - Background Accessibility Scanning (with Spatial Deadband Lock)

    private func scheduleDebouncedFrontAXScan(delay: TimeInterval = 0.06) {
        axDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleFrontAXScan()
            }
        }
        axDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleFrontAXScan() {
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

    private func scheduleFullAXScan() {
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

    private func applyAddressBarRegions(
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

    private func applyAXRegions(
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

    // MARK: - Selective Metal GPU Blur/Pixelate Backdrop (Zero Pixel Swimming!)

    private func scheduleSelectiveBackdropRender(
        dirtyMasks: [CGDirectDisplayID: DirtyTileMask],
        forceAll: Bool
    ) {
        // Hardware NSVisualEffectView handles `.blur` and `.bar` with 0% CPU! Only `.pixelate` needs Metal crops.
        guard settings.blurStyle == .pixelate else { return }
        guard !lastRenderPatches.isEmpty else { return }
        if isActivelyDragging { return }

        if isBackdropRendering {
            if forceAll { forceAllBackdropRerender = true }
            for (dispID, mask) in dirtyMasks {
                pendingBackdropDirtyMasks[dispID] = (pendingBackdropDirtyMasks[dispID]?.union(mask)) ?? mask
            }
            return
        }

        let frames = streamEngine.allLatestFrames()
        guard !frames.isEmpty else { return }

        // Select ONLY patches that are new, moved/resized, touched by a dirty tile, or forced by slider change!
        var patchesToRender: [RenderPatch] = []
        for patch in lastRenderPatches where !patch.isRevealed {
            let needsRender: Bool
            if forceAll {
                needsRender = true
            } else if renderedFrameByPieceKey[patch.pieceKey] != patch.frame {
                needsRender = true
            } else if let mask = dirtyMasks[patch.displayID],
                      let dispFrame = frames[patch.displayID]?.displayCocoaFrame,
                      mask.intersects(cocoaRect: patch.frame, in: dispFrame) {
                needsRender = true
            } else {
                needsRender = false
            }
            if needsRender {
                patchesToRender.append(patch)
            }
        }

        guard !patchesToRender.isEmpty else { return }
        let targetPatches = patchesToRender

        isBackdropRendering = true
        lastBackdropRenderTime = CFAbsoluteTimeGetCurrent()
        let style = settings.blurStyle
        let intensity = settings.blurIntensity
        lastRenderedStyle = style
        lastRenderedIntensity = intensity
        let renderer = backdropRenderer

        renderQueue.async { [weak self] in
            var allImages: [String: CGImage] = [:]
            for (_, frame) in frames {
                let onDisplay = targetPatches.filter { frame.displayCocoaFrame.intersects($0.frame) }
                guard !onDisplay.isEmpty else { continue }
                let rendered = renderer.renderPatchCrops(
                    patches: onDisplay,
                    from: frame.pixelBuffer,
                    displayCocoaFrame: frame.displayCocoaFrame,
                    style: style,
                    intensity: intensity
                )
                for (key, img) in rendered {
                    allImages[key] = img
                }
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isBackdropRendering = false
                guard self.isRunning, self.overlay.isEnabled else { return }
                if !allImages.isEmpty {
                    for patch in targetPatches where allImages[patch.pieceKey] != nil {
                        self.renderedFrameByPieceKey[patch.pieceKey] = patch.frame
                    }
                    self.overlay.applyBackdropImages(allImages)
                }
                if self.forceAllBackdropRerender || !self.pendingBackdropDirtyMasks.isEmpty {
                    let nextForce = self.forceAllBackdropRerender
                    let nextMasks = self.pendingBackdropDirtyMasks
                    self.forceAllBackdropRerender = false
                    self.pendingBackdropDirtyMasks.removeAll()
                    self.scheduleSelectiveBackdropRender(dirtyMasks: nextMasks, forceAll: nextForce)
                }
            }
        }
    }

    // MARK: - Global Interaction, Instant Drag, Terminal Typing & Scroll Handling

    private func setupGlobalInteractionMonitor() {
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

    private func handleGlobalEvent(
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
    private func applyLiveTrackpadScroll(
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

    private func resolveScrollViewportAsync(at mouse: CGPoint, in window: WindowSnapshot) {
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

    private func scheduleScrollSettleReconcile(delay: TimeInterval) {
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

    private func attachAXObserver(to pid: pid_t) {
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

    private func detachAXObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        axObserver = nil
        observedPID = 0
    }

    private func handleAXNotification(_ name: String) {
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

    private func setupWorkspaceNotifications() {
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

    private func handleScreensChanged() async {
        guard isRunning else { return }
        startDisplayLink()
        if needsVisualStream && streamEngine.isAuthorized {
            startAccurateWarmupIfNeeded()
            await streamEngine.start()
            scheduleFullOCRPass(forceSweep: true)
        }
    }

    // MARK: - Helpers

    private func makePipeline() -> DetectionPipeline {
        DetectionPipeline(
            userTerms: settings.userTerms,
            enabledCategories: settings.effectiveEnabledCategories,
            customRegexes: settings.customRegexes,
            matchInsideWords: settings.matchInsideWords
        )
    }

    private func rectsMatchForContinuity(_ a: CGRect, _ b: CGRect) -> Bool {
        let inter = a.intersection(b)
        if !inter.isNull {
            let union = a.union(b)
            let iou = (inter.width * inter.height) / max(1, union.width * union.height)
            if iou >= 0.22 { return true }
        }
        let dx = abs(a.midX - b.midX)
        let dy = abs(a.midY - b.midY)
        return dx < 32 && dy < 18 && abs(a.height - b.height) < 16
    }

    private func publishTelemetry() {
        var countsByApp: [String: Int] = [:]
        var countedLogicalIDs = Set<UUID>()
        let allTracked = axPatches + addressBarPatches + ocrPatches + facePatches + barcodePatches + customPatches
        let visibleIDs = Set(lastRenderPatches.map(\.id))

        for patch in allTracked where visibleIDs.contains(patch.id) {
            guard !countedLogicalIDs.contains(patch.id) else { continue }
            countedLogicalIDs.insert(patch.id)
            if let wid = patch.anchor?.windowID, let win = lastWindowsByID[wid], !win.ownerName.isEmpty {
                countsByApp[win.ownerName, default: 0] += 1
            } else {
                countsByApp["Screen", default: 0] += 1
            }
        }
        let appStats = countsByApp
            .map { AppProtectionStat(appName: $0.key, count: $0.value) }
            .sorted { ($0.count, $0.appName) > ($1.count, $1.appName) }

        let telemetry = LiveTelemetry(
            activePatches: lastRenderPatches.count,
            axPatchCount: axPatches.count + addressBarPatches.count,
            ocrPatchCount: ocrPatches.count + facePatches.count + barcodePatches.count,
            customAreaCount: customPatches.count,
            isHighRefresh: isCurrentlyHighRefresh,
            targetFPS: isCurrentlyHighRefresh ? maxScreenFPS : 12,
            isStreamingOCR: streamEngine.isStreaming,
            lastOCRMs: lastOCRDurationMs,
            protectedApps: appStats
        )
        NotificationCenter.default.post(
            name: .liveTelemetryUpdated,
            object: nil,
            userInfo: ["telemetry": telemetry]
        )
    }
}
