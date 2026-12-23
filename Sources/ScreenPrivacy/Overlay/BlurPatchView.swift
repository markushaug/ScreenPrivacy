import AppKit
import QuartzCore

/// How a sensitive region is obscured.
enum BlurStyle: String, CaseIterable, Codable, Sendable {
    case blur       // hardware WindowServer behindWindow blur (0% CPU, zero flash!)
    case pixelate   // coarse mosaic
    case bar        // solid opaque bar

    var displayName: String {
        switch self {
        case .blur: return "Blur"
        case .pixelate: return "Pixelate"
        case .bar: return "Black bar"
        }
    }
}

/// Hardware-composited redaction patch view.
///
/// Architecture:
/// - `effectView` (`NSVisualEffectView`, `.behindWindow`) blurs live underlying pixels in WindowServer at 120Hz (0% CPU).
/// - `overlayHostView` is an explicit sibling `NSView` ordered `.above` `effectView` so the frost tint,
///   mosaic layer, **Hover-to-Peek charging progress bar**, and **dashed reveal box** ALWAYS render visibly on top!
@MainActor
final class BlurPatchView: NSView {
    private let effectView: NSVisualEffectView
    private let overlayHostView: NSView
    private let mosaicLayer = CALayer()
    private let frostOverlay = CALayer()
    private let progressTrackLayer = CALayer()
    private let progressFillLayer = CALayer()
    private let revealBorderLayer = CAShapeLayer()

    private var currentHoverProgress: CGFloat = 0
    private var currentIsRevealed = false
    private var hasMosaicImage = false

    var blurStyle: BlurStyle = .blur {
        didSet {
            if oldValue != blurStyle { applyStyle() }
        }
    }

    var intensity: Double = 22 {
        didSet {
            if abs(oldValue - intensity) > 0.5 { applyStyle() }
        }
    }

    override init(frame frameRect: NSRect) {
        let localBounds = NSRect(origin: .zero, size: frameRect.size)
        effectView = NSVisualEffectView(frame: localBounds)
        overlayHostView = NSView(frame: localBounds)
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerRadius = 5

        // 1. Bottom subview: Hardware 120Hz WindowServer live backdrop blur
        effectView.autoresizingMask = [.width, .height]
        effectView.blendingMode = .behindWindow
        effectView.material = .hudWindow
        effectView.state = .active
        effectView.wantsLayer = true
        addSubview(effectView)

        // 2. Top subview (strictly above effectView!): hosts frost tint, mosaic, hover progress bar & reveal box
        overlayHostView.autoresizingMask = [.width, .height]
        overlayHostView.wantsLayer = true
        let hostLayer = CALayer()
        hostLayer.frame = localBounds
        hostLayer.masksToBounds = true
        overlayHostView.layer = hostLayer
        addSubview(overlayHostView, positioned: .above, relativeTo: effectView)

        let noAnim: [String: CAAction] = [
            "position": NSNull(), "bounds": NSNull(), "frame": NSNull(),
            "contents": NSNull(), "hidden": NSNull(), "backgroundColor": NSNull(), "path": NSNull()
        ]

        mosaicLayer.contentsGravity = .resize
        mosaicLayer.magnificationFilter = .nearest
        mosaicLayer.minificationFilter = .nearest
        mosaicLayer.masksToBounds = true
        mosaicLayer.isHidden = true
        mosaicLayer.actions = noAnim
        hostLayer.addSublayer(mosaicLayer)

        frostOverlay.masksToBounds = true
        frostOverlay.actions = noAnim
        hostLayer.addSublayer(frostOverlay)

        // Hover-to-Peek dwell progress bar along the bottom edge (zPosition above frost/mosaic!)
        progressTrackLayer.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.24).cgColor
        progressTrackLayer.zPosition = 20
        progressTrackLayer.isHidden = true
        progressTrackLayer.actions = noAnim
        hostLayer.addSublayer(progressTrackLayer)

        progressFillLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        progressFillLayer.cornerRadius = 1.25
        progressFillLayer.actions = noAnim
        progressTrackLayer.addSublayer(progressFillLayer)

        // Dashed highlight box when revealed
        revealBorderLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.06).cgColor
        revealBorderLayer.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.88).cgColor
        revealBorderLayer.lineWidth = 1.5
        revealBorderLayer.lineDashPattern = [4, 3]
        revealBorderLayer.zPosition = 25
        revealBorderLayer.isHidden = true
        revealBorderLayer.actions = noAnim
        hostLayer.addSublayer(revealBorderLayer)

        applyStyle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        currentHoverProgress = 0
        currentIsRevealed = false
        hasMosaicImage = false
        mosaicLayer.contents = nil
        effectView.alphaValue = 1.0
        effectView.isHidden = false
        frostOverlay.opacity = 1.0
        mosaicLayer.opacity = 1.0
        progressTrackLayer.isHidden = true
        revealBorderLayer.isHidden = true
        applyStyle()
    }

    func updateGeometry(localFrame: CGRect) {
        if frame != localFrame {
            frame = localFrame
        }
        let b = CGRect(origin: .zero, size: localFrame.size)
        let adaptiveRadius = min(6.0, max(3.5, localFrame.height * 0.22))
        if layer?.cornerRadius != adaptiveRadius {
            layer?.cornerRadius = adaptiveRadius
            overlayHostView.layer?.cornerRadius = adaptiveRadius
        }
        if effectView.frame != b { effectView.frame = b }
        if overlayHostView.frame != b { overlayHostView.frame = b }
        if mosaicLayer.frame != b { mosaicLayer.frame = b }
        if frostOverlay.frame != b { frostOverlay.frame = b }
        layoutHoverOverlays(in: b)
    }

    func setBackdropImage(_ image: CGImage?) {
        hasMosaicImage = (image != nil)
        mosaicLayer.contents = image
        if blurStyle == .pixelate {
            applyStyle()
        }
    }

    func updateHover(progress: CGFloat, isRevealed: Bool) {
        let clamped = max(0, min(1, progress))
        let stateChanged = (isRevealed != currentIsRevealed)
        let progressChanged = abs(clamped - currentHoverProgress) > 0.005
        guard stateChanged || progressChanged else { return }

        currentHoverProgress = clamped
        currentIsRevealed = isRevealed

        let b = CGRect(origin: .zero, size: bounds.size)
        layoutHoverOverlays(in: b)

        if stateChanged {
            if isRevealed {
                // Smoothly fade out the blur & show the crisp dashed peek box
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.12
                    effectView.animator().alphaValue = 0.0
                }
                frostOverlay.isHidden = true
                mosaicLayer.isHidden = true
                revealBorderLayer.isHidden = false
                layer?.borderWidth = 0
            } else {
                // Restore blur immediately on pointer exit
                effectView.alphaValue = 1.0
                revealBorderLayer.isHidden = true
                applyStyle()
            }
        }
    }

    private func layoutHoverOverlays(in b: CGRect) {
        let isCharging = !currentIsRevealed && currentHoverProgress > 0.015
        progressTrackLayer.isHidden = !isCharging
        if isCharging {
            let h: CGFloat = min(3.5, max(2.5, b.height * 0.13))
            progressTrackLayer.frame = CGRect(x: 0, y: 0, width: b.width, height: h)
            progressFillLayer.frame = CGRect(x: 0, y: 0, width: max(2, b.width * currentHoverProgress), height: h)
        }
        if currentIsRevealed {
            revealBorderLayer.frame = b
            let inset = b.insetBy(dx: 0.75, dy: 0.75)
            if inset.width > 1 && inset.height > 1 {
                revealBorderLayer.path = CGPath(roundedRect: inset, cornerWidth: 4, cornerHeight: 4, transform: nil)
            }
        }
    }

    private func applyStyle() {
        guard let rootLayer = layer else { return }
        if currentIsRevealed { return }

        effectView.alphaValue = 1.0
        switch blurStyle {
        case .bar:
            effectView.isHidden = true
            mosaicLayer.isHidden = true
            frostOverlay.isHidden = false
            frostOverlay.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.98).cgColor
            rootLayer.borderWidth = 0.5
            rootLayer.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.10).cgColor

        case .blur:
            effectView.isHidden = false
            mosaicLayer.isHidden = true
            frostOverlay.isHidden = false
            let targetMaterial: NSVisualEffectView.Material = (intensity >= 26) ? .hudWindow : .popover
            if effectView.material != targetMaterial {
                effectView.material = targetMaterial
            }
            let normalized = max(0.0, min(1.0, (intensity - 6.0) / 44.0))
            let veilAlpha = 0.10 + normalized * 0.42
            frostOverlay.backgroundColor = NSColor(calibratedWhite: 0.50, alpha: veilAlpha).cgColor
            rootLayer.borderWidth = 0.5
            rootLayer.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16).cgColor

        case .pixelate:
            if hasMosaicImage {
                effectView.isHidden = true
                mosaicLayer.isHidden = false
                frostOverlay.isHidden = true
            } else {
                effectView.isHidden = false
                mosaicLayer.isHidden = true
                frostOverlay.isHidden = false
                frostOverlay.backgroundColor = NSColor(calibratedWhite: 0.50, alpha: 0.25).cgColor
            }
            rootLayer.borderWidth = 0.5
            rootLayer.borderColor = NSColor(calibratedWhite: 0.0, alpha: 0.18).cgColor
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
