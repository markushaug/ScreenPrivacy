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
    let scanner: AccessibilityScanner
    let ocrScanner = OCRScanner()
    let streamEngine = ScreenStreamEngine()
    let backdropRenderer = ScreenBackdropRenderer()
    let overlay: OverlayManager
    let settings: SettingsStore

    let selfPID = ProcessInfo.processInfo.processIdentifier

    // Independent parallel execution queues
    let windowQueue = DispatchQueue(label: "com.markus.screenprivacy.windows", qos: .userInteractive)
    let axQueue = DispatchQueue(label: "com.markus.screenprivacy.ax", qos: .userInitiated)
    let fastOCRQueue = DispatchQueue(label: "com.markus.screenprivacy.ocr.fast", qos: .userInteractive)
    let accurateOCRQueue = DispatchQueue(label: "com.markus.screenprivacy.ocr.accurate", qos: .userInitiated)
    let warmupQueue = DispatchQueue(label: "com.markus.screenprivacy.warmup", qos: .utility)
    let renderQueue = DispatchQueue(label: "com.markus.screenprivacy.metal", qos: .userInitiated)

    var isAccurateModelWarm = false
    var hasStartedAccurateWarmup = false

    // Display-synced 120Hz / 12Hz adaptive loop
    var displayLink: CADisplayLink?
    var maxScreenFPS: Int = 60
    var highRefreshUntil: CFTimeInterval = 0
    var isCurrentlyHighRefresh = false

    // Timers & non-starving schedulers
    var fullAXTimer: Timer?
    var accurateThrottleWorkItem: DispatchWorkItem?
    var microChangeDrainWorkItem: DispatchWorkItem?
    var keystrokeOCRWorkItem: DispatchWorkItem?
    var axDebounceWorkItem: DispatchWorkItem?
    var telemetryTimer: Timer?
    var permissionRecoveryTimer: Timer?

    // Separate patch stores
    var axPatches: [TrackedPatch] = []
    var addressBarPatches: [TrackedPatch] = []
    var ocrPatches: [TrackedPatch] = []
    var facePatches: [TrackedPatch] = []
    var barcodePatches: [TrackedPatch] = []
    var customPatches: [TrackedPatch] = []

    var testPatch: RenderPatch?
    var testPatchClearWorkItem: DispatchWorkItem?

    // Window snapshot & texture cache state
    var lastSnapshots: [WindowSnapshot] = []
    var lastWindowsByID: [CGWindowID: WindowSnapshot] = [:]
    var lastRenderPatches: [RenderPatch] = []
    /// Tracks which pieceKeys already have a sharp, locked Metal texture at their exact frame so stationary patches never shimmer!
    var renderedFrameByPieceKey: [String: CGRect] = [:]
    var lastRenderedStyle: BlurStyle?
    var lastRenderedIntensity: Double = -1
    var lastTopologyRefreshTime: CFTimeInterval = 0
    var isTopologyRefreshInFlight = false

    // Hover-to-Reveal (Peek) state
    var hoveredPatchID: UUID?
    var hoverStartTime: CFTimeInterval = 0
    var hoverLastInsideTime: CFTimeInterval = 0
    var revealedPatchID: UUID?
    var revealedRectAnchor: CGRect?

    // Interaction / scroll / drag state
    var isLeftMouseDown = false
    var lastDragEventTime: CFTimeInterval = 0
    var lastWindowMoveTime: CFTimeInterval = 0
    var lastScrollEventTime: CFTimeInterval = 0
    var scrollSettleWorkItem: DispatchWorkItem?
    var activeScrollWindowID: CGWindowID?
    var activeScrollViewportRect: CGRect?
    var isResolvingScrollViewport = false
    var cumulativeScrollYByDisplay: [CGDirectDisplayID: CGFloat] = [:]
    /// Timestamped ring buffer of cumulative scroll Y per display so `SCStream` frames photographed
    /// 20–50ms earlier are compensated by the exact scroll delta since `frame.timestamp`!
    var scrollHistoryByDisplay: [CGDirectDisplayID: [(ts: CFTimeInterval, y: CGFloat)]] = [:]

    // Flight guards
    var isFrontAXScanning = false
    var isFullAXScanning = false
    var needsFollowUpFullAXScan = false
    var isFastOCRRunning = false
    var isAccurateOCRRunning = false
    var isBackdropRendering = false
    var pendingBackdropDirtyMasks: [CGDirectDisplayID: DirtyTileMask] = [:]
    var forceAllBackdropRerender = false

    // Per-tile dirty mask accumulators for fast (~12ms) vs accurate (~60ms) passes
    var pendingFastMasks: [CGDirectDisplayID: DirtyTileMask] = [:]
    var pendingAccurateMasks: [CGDirectDisplayID: DirtyTileMask] = [:]
    var forceFullCleanSweepOnNextAccurate = false
    var lastFastOCRStartTime: CFTimeInterval = 0
    /// 4-token instant burst bucket (refills at 5.0 tokens/sec): gives 0ms instant real-time response
    /// on fresh changes while capping sustained passive background streaming to < 5% CPU!
    var fastOCRTokenBucket: Double = 4.0
    var lastTokenRefillTime: CFTimeInterval = CFAbsoluteTimeGetCurrent()
    var lastFrontAXCompleteTime: CFTimeInterval = 0
    var lastUserInputTime: CFTimeInterval = 0
    var lastBoundsCheckTime: CFTimeInterval = 0
    var lastBackdropRenderTime: CFTimeInterval = 0
    var lastOCRDurationMs: Double = 0
    var isRunning = false

    // Global event monitors & AXObserver
    var globalMonitor: Any?
    var axObserver: AXObserver?
    var observedPID: pid_t = 0

    var isActivelyDragging: Bool {
        isLeftMouseDown && (CFAbsoluteTimeGetCurrent() - lastDragEventTime) < 0.14
    }

    var isScrollingRecently: Bool {
        (CFAbsoluteTimeGetCurrent() - lastScrollEventTime) < 0.30
    }

    /// True while trackpad/mouse `.scrollWheel` events are actively streaming (fingers or momentum).
    var isActivelyTrackpadScrolling: Bool {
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

    var needsVisualStream: Bool {
        settings.ocrFallbackEnabled
            || settings.enabledCategories.contains(.face)
            || settings.enabledCategories.contains(.qrCode)
            || settings.blurStyle == .pixelate
    }

    func checkAndStartStreamIfAuthorized(forceTry: Bool = false) {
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

    func startDisplayLink() {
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

    func bumpHighRefreshRate(duration: CFTimeInterval = 0.75) {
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

    func requestBackgroundTopologyRefresh(force: Bool) {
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

    func applyTopology(_ snaps: [WindowSnapshot]) {
        lastSnapshots = snaps
        var byID: [CGWindowID: WindowSnapshot] = [:]
        byID.reserveCapacity(snaps.count)
        for s in snaps { byID[s.windowID] = s }
        lastWindowsByID = byID
    }

    func didTopologyChange(from old: [WindowSnapshot], to new: [WindowSnapshot]) -> Bool {
        if old.count != new.count { return true }
        for i in old.indices {
            if old[i].windowID != new[i].windowID || old[i].zIndex != new[i].zIndex {
                return true
            }
        }
        return false
    }


    // MARK: - Helpers

    func makePipeline() -> DetectionPipeline {
        DetectionPipeline(
            userTerms: settings.userTerms,
            enabledCategories: settings.effectiveEnabledCategories,
            customRegexes: settings.customRegexes,
            matchInsideWords: settings.matchInsideWords
        )
    }

    func rectsMatchForContinuity(_ a: CGRect, _ b: CGRect) -> Bool {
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

    func publishTelemetry() {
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
