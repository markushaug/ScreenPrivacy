import AppKit
import QuartzCore

/// A borderless, transparent, click-through window covering one display.
/// Pools & reuses hardware-backed `BlurPatchView` instances so WindowServer never reallocates
/// backdrop handles and patches NEVER flash when resized, split, or updated.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayWindowController {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    private let window: OverlayWindow
    private let container: NSView
    private var viewsByKey: [String: BlurPatchView] = [:]
    /// Recycled view pool so views are hidden & reused rather than destroyed/recreated (zero backdrop flicker!).
    private var reusePool: [BlurPatchView] = []
    private let maxPoolSize = 48

    var windowID: CGWindowID {
        CGWindowID(max(0, window.windowNumber))
    }

    var style: BlurStyle = .blur {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for v in viewsByKey.values { v.blurStyle = style }
            for v in reusePool { v.blurStyle = style }
            CATransaction.commit()
        }
    }

    var intensity: Double = 22 {
        didSet {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for v in viewsByKey.values { v.intensity = intensity }
            for v in reusePool { v.intensity = intensity }
            CATransaction.commit()
        }
    }

    var expectsLiveBackdrop: Bool = false

    var includeInScreenShare: Bool = true {
        didSet {
            window.sharingType = includeInScreenShare ? .readOnly : .none
        }
    }

    init(screen: NSScreen) {
        self.screen = screen
        self.displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
        let frame = screen.frame

        window = OverlayWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        window.level = NSWindow.Level(rawValue: max(Int(CGWindowLevelForKey(.floatingWindow)) + 10, dockLevel - 1))
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.sharingType = .readOnly

        container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        window.contentView = container
    }

    func show() {
        window.orderFrontRegardless()
    }

    func hide() {
        window.orderOut(nil)
    }

    func update(patches: [RenderPatch]) {
        let screenFrame = screen.frame
        var activeKeys = Set<String>()
        activeKeys.reserveCapacity(patches.count)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // First recycle inactive views into `reusePool` so newly keyed patches can immediately reuse
        // an already-mounted NSVisualEffectView with zero WindowServer backdrop flash!
        var neededKeys = Set<String>()
        for patch in patches where screenFrame.intersects(patch.frame) {
            neededKeys.insert(patch.pieceKey)
        }
        for (key, view) in viewsByKey where !neededKeys.contains(key) {
            viewsByKey.removeValue(forKey: key)
            if reusePool.count < maxPoolSize {
                view.isHidden = true
                reusePool.append(view)
            } else {
                view.removeFromSuperview()
            }
        }

        for patch in patches {
            guard screenFrame.intersects(patch.frame) else { continue }
            activeKeys.insert(patch.pieceKey)

            let localFrame = CGRect(
                x: patch.frame.origin.x - screenFrame.origin.x,
                y: patch.frame.origin.y - screenFrame.origin.y,
                width: patch.frame.width,
                height: patch.frame.height
            )

            let patchView: BlurPatchView
            if let existing = viewsByKey[patch.pieceKey] {
                patchView = existing
            } else if let recycled = reusePool.popLast() {
                recycled.prepareForReuse()
                recycled.blurStyle = style
                recycled.intensity = intensity
                recycled.updateGeometry(localFrame: localFrame)
                recycled.isHidden = false
                viewsByKey[patch.pieceKey] = recycled
                patchView = recycled
            } else {
                let created = BlurPatchView(frame: localFrame)
                created.blurStyle = style
                created.intensity = intensity
                container.addSubview(created)
                viewsByKey[patch.pieceKey] = created
                patchView = created
            }

            if patchView.blurStyle != style { patchView.blurStyle = style }
            if patchView.intensity != intensity { patchView.intensity = intensity }
            patchView.updateGeometry(localFrame: localFrame)
            patchView.updateHover(progress: patch.hoverProgress, isRevealed: patch.isRevealed)
        }

        CATransaction.commit()
    }

    func applyBackdropImages(_ images: [String: CGImage]) {
        guard !images.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (pieceKey, view) in viewsByKey {
            if let exact = images[pieceKey] {
                view.setBackdropImage(exact)
            } else if let hashIdx = pieceKey.firstIndex(of: "#") {
                let baseID = String(pieceKey[..<hashIdx])
                if let fallback = images[baseID] {
                    view.setBackdropImage(fallback)
                }
            }
        }
        CATransaction.commit()
    }

    func clearBackdropImages() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in viewsByKey.values {
            view.setBackdropImage(nil)
        }
        CATransaction.commit()
    }

    func clear() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in viewsByKey.values { view.removeFromSuperview() }
        for view in reusePool { view.removeFromSuperview() }
        viewsByKey.removeAll()
        reusePool.removeAll()
        CATransaction.commit()
    }
}
