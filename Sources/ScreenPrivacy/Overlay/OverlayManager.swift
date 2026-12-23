import AppKit

/// Owns one click-through overlay window per connected display and fans render patches
/// and live GPU blur/pixelate textures out to them.
@MainActor
final class OverlayManager {
    private var controllers: [OverlayWindowController] = []
    private(set) var isEnabled = false
    private var lastPatches: [RenderPatch] = []

    /// Exact `CGWindowID`s of our transparent overlay windows ONLY (does NOT include Settings or Share View!).
    var overlayWindowIDs: Set<CGWindowID> {
        Set(controllers.map(\.windowID).filter { $0 != 0 })
    }

    var style: BlurStyle = .blur {
        didSet {
            controllers.forEach { $0.style = style }
            if style == .bar {
                controllers.forEach { $0.clearBackdropImages() }
            }
        }
    }

    var intensity: Double = 18 {
        didSet { controllers.forEach { $0.intensity = intensity } }
    }

    var includeInScreenShare: Bool = true {
        didSet { controllers.forEach { $0.includeInScreenShare = includeInScreenShare } }
    }

    var expectsLiveBackdrop: Bool = false {
        didSet {
            guard oldValue != expectsLiveBackdrop else { return }
            controllers.forEach { $0.expectsLiveBackdrop = expectsLiveBackdrop }
        }
    }

    var onScreensChanged: (() -> Void)?

    init() {
        rebuildForScreens()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    @objc private func screensChanged() {
        rebuildForScreens()
        onScreensChanged?()
    }

    private func rebuildForScreens() {
        let wasEnabled = isEnabled
        controllers.forEach { $0.hide() }
        controllers = NSScreen.screens.map { screen in
            let c = OverlayWindowController(screen: screen)
            c.style = style
            c.intensity = intensity
            c.includeInScreenShare = includeInScreenShare
            c.expectsLiveBackdrop = expectsLiveBackdrop
            return c
        }
        if wasEnabled {
            setEnabled(true)
            if !lastPatches.isEmpty {
                update(patches: lastPatches)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            controllers.forEach { $0.show() }
        } else {
            controllers.forEach { $0.hide() }
        }
    }

    func update(patches: [RenderPatch]) {
        lastPatches = patches
        guard isEnabled else { return }
        controllers.forEach { $0.update(patches: patches) }
    }

    func applyBackdropImages(_ images: [String: CGImage]) {
        guard isEnabled, !images.isEmpty else { return }
        controllers.forEach { $0.applyBackdropImages(images) }
    }

    func clearAll() {
        lastPatches = []
        controllers.forEach { $0.clear() }
    }
}
