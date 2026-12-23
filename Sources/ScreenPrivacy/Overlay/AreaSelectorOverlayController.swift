import AppKit
import QuartzCore

private final class AreaSelectionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class AreaSelectionView: NSView {
    let displayID: CGDirectDisplayID
    let onSelect: (CGRect, CGDirectDisplayID) -> Void
    let onCancel: () -> Void

    private var dragStart: CGPoint?
    private var dragCurrent: CGPoint?
    private let selectionLayer = CAShapeLayer()
    private let hintPill = NSTextField(labelWithString: "Drag over any image, chart, or area to blur  ·  Esc to cancel")

    init(
        frame: NSRect,
        displayID: CGDirectDisplayID,
        onSelect: @escaping (CGRect, CGDirectDisplayID) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.displayID = displayID
        self.onSelect = onSelect
        self.onCancel = onCancel
        super.init(frame: frame)

        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 0.14).cgColor

        selectionLayer.fillColor = NSColor.white.withAlphaComponent(0.14).cgColor
        selectionLayer.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
        selectionLayer.lineWidth = 1.5
        selectionLayer.isHidden = true
        layer?.addSublayer(selectionLayer)

        hintPill.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        hintPill.textColor = .white
        hintPill.alignment = .center
        hintPill.wantsLayer = true
        hintPill.drawsBackground = true
        hintPill.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.85)
        hintPill.layer?.cornerRadius = 8
        hintPill.layer?.masksToBounds = true
        hintPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintPill)

        NSLayoutConstraint.activate([
            hintPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintPill.topAnchor.constraint(equalTo: topAnchor, constant: 54),
            hintPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 360),
            hintPill.heightAnchor.constraint(equalToConstant: 30)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragStart = pt
        dragCurrent = pt
        updateSelectionPath()
    }

    override func mouseDragged(with event: NSEvent) {
        dragCurrent = convert(event.locationInWindow, from: nil)
        updateSelectionPath()
    }

    override func mouseUp(with event: NSEvent) {
        let end = convert(event.locationInWindow, from: nil)
        guard let start = dragStart else {
            onCancel()
            return
        }
        dragStart = nil
        dragCurrent = nil

        let localRect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        guard localRect.width >= 10, localRect.height >= 10, let win = window else {
            onCancel()
            return
        }
        let globalRect = win.convertToScreen(localRect)
        onSelect(globalRect, displayID)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancel()
    }

    private func updateSelectionPath() {
        guard let start = dragStart, let current = dragCurrent else {
            selectionLayer.isHidden = true
            return
        }
        let rect = CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selectionLayer.isHidden = false
        selectionLayer.path = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
        CATransaction.commit()
    }
}

/// Interactive drag-to-blur selector across all connected displays (`⌘⇧B`).
/// Pins a window-locked blur region to whichever window sits underneath the dragged rectangle.
@MainActor
final class AreaSelectorOverlayController {
    private var windows: [AreaSelectionWindow] = []
    private var keyMonitor: Any?

    var isSelecting: Bool { !windows.isEmpty }

    func beginSelection(onSelected: @escaping (CGRect, CGDirectDisplayID) -> Void) {
        cancel()

        for screen in NSScreen.screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) } ?? CGMainDisplayID()
            let frame = screen.frame
            let win = AreaSelectionWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.level = .screenSaver
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            win.sharingType = .none

            let view = AreaSelectionView(
                frame: NSRect(origin: .zero, size: frame.size),
                displayID: displayID,
                onSelect: { [weak self] rect, dispID in
                    self?.cancel()
                    onSelected(rect, dispID)
                },
                onCancel: { [weak self] in
                    self?.cancel()
                }
            )
            win.contentView = view
            windows.append(win)
        }

        NSApp.activate(ignoringOtherApps: true)
        for win in windows {
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(win.contentView)
        }
        NSCursor.crosshair.push()

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }
    }

    func cancel() {
        if !windows.isEmpty {
            NSCursor.pop()
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        for win in windows {
            win.orderOut(nil)
        }
        windows.removeAll()
    }
}
