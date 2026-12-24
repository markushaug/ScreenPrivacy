import AppKit
import ApplicationServices
import CoreGraphics
import QuartzCore

extension LiveTracker {
    // MARK: - Stabilized Neighbor Merging, Occlusion Subtraction & Selective Backdrop Rendering

    func recomposeAndRender(forceAllBackdrops: Bool) {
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

    func clearHoverState() {
        hoveredPatchID = nil
        revealedPatchID = nil
        revealedRectAnchor = nil
        hoverStartTime = 0
        hoverLastInsideTime = 0
    }

    func updateHoverState(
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


    // MARK: - Selective Metal GPU Blur/Pixelate Backdrop (Zero Pixel Swimming!)

    func scheduleSelectiveBackdropRender(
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

}
