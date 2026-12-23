import AppKit
import Combine

/// Entry point. Runs as a native macOS app with a clean menu bar item, Saved Profiles,
/// drag-to-blur Custom Areas (`⌘⇧B`), localhost Browser Extension sync, and 120Hz real-time redaction.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var toggleMenuItem: NSMenuItem?
    private var clearAreasMenuItem: NSMenuItem?
    private var checkUpdatesMenuItem: NSMenuItem?
    private var profilesSubmenu: NSMenu?
    private var styleMenuItems: [BlurStyle: NSMenuItem] = [:]
    private var updateCancellable: AnyCancellable?

    private let overlay = OverlayManager()
    private let areaSelector = AreaSelectorOverlayController()
    private let permissions = PermissionsManager()
    private let scanner = AccessibilityScanner()
    private let settings = SettingsStore.shared
    private let settingsWindow = SettingsWindowController()
    private let bridge = LocalBridgeServer.shared

    private var tracker: LiveTracker!
    private var globalEventMonitor: Any?
    private var localEventMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMainMenu()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyOverlaySettings()

        tracker = LiveTracker(
            scanner: scanner,
            overlay: overlay,
            settings: settings
        )

        bridge.isProtectionActiveProvider = { [weak self] in
            self?.overlay.isEnabled ?? true
        }
        bridge.onToggleProtection = { [weak self] in
            self?.togglePrivacy()
        }
        bridge.start()

        setupStatusItem()
        setupGlobalHotkey()
        setupNotificationObservers()

        settingsWindow.show()
        enableLivePrivacy()

        updateCancellable = UpdateChecker.shared.$state.sink { [weak self] state in
            if case let .available(info) = state {
                self?.checkUpdatesMenuItem?.title = "Update Available (v\(info.version))…"
            } else {
                self?.checkUpdatesMenuItem?.title = "Check for Updates…"
            }
        }
        UpdateChecker.shared.scheduleAutomaticCheckIfNeeded()

        if !permissions.isAccessibilityTrusted {
            permissions.requestAccessibility()
        }
        if settings.ocrFallbackEnabled && !permissions.isScreenRecordingAuthorized {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let granted = await self.permissions.requestScreenRecordingPrompt()
                if granted {
                    NotificationCenter.default.post(name: .screenRecordingPermissionGranted, object: nil)
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            settingsWindow.show()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        areaSelector.cancel()
        tracker?.stop()
        overlay.setEnabled(false)
        overlay.clearAll()
        bridge.stop()
    }

    /// Standard macOS Application menu bar so `⌘Q` (Quit), `⌘W` (Close Window), `⌘H` (Hide),
    /// `⌘,` (Settings), and `⌘C/⌘V/⌘A/⌘Z` inside text fields all work natively!
    private func setupMainMenu() {
        let mainMenu = NSMenu(title: "MainMenu")

        // 1. App Menu ("ScreenPrivacy" next to the  Apple icon)
        let appMenuItem = NSMenuItem(title: "ScreenPrivacy", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "ScreenPrivacy")
        let about = NSMenuItem(title: "About ScreenPrivacy", action: #selector(openAbout), keyEquivalent: "")
        about.target = self
        appMenu.addItem(about)

        let checkUpdates = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdates.target = self
        appMenu.addItem(checkUpdates)
        appMenu.addItem(.separator())

        let prefs = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())

        appMenu.addItem(withTitle: "Hide ScreenPrivacy", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())

        appMenu.addItem(withTitle: "Quit ScreenPrivacy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. Edit Menu (enables standard ⌘X, ⌘C, ⌘V, ⌘A, ⌘Z in all SwiftUI/AppKit text fields)
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 3. Window Menu (⌘W closes Settings window while keeping menu bar protection active; ⌘M minimizes)
        let winMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenuItem.submenu = winMenu
        mainMenu.addItem(winMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = winMenu
    }

    private func applyOverlaySettings() {
        overlay.style = settings.blurStyle
        overlay.intensity = settings.blurIntensity
        overlay.includeInScreenShare = settings.includeInScreenShare
        for (style, item) in styleMenuItems {
            item.state = (style == settings.blurStyle) ? .on : .off
        }
        rebuildProfilesMenu()
    }

    private func rebuildProfilesMenu() {
        guard let submenu = profilesSubmenu else { return }
        submenu.removeAllItems()
        for profile in settings.profiles {
            let item = NSMenuItem(title: profile.name, action: #selector(selectProfileFromMenu(_:)), keyEquivalent: "")
            item.representedObject = profile.id
            item.state = (profile.id == settings.activeProfileID) ? .on : .off
            item.target = self
            submenu.addItem(item)
        }
    }

    private func setupNotificationObservers() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(settingsChanged), name: .settingsDidChange, object: nil)
        nc.addObserver(self, selector: #selector(togglePrivacy), name: .toggleProtectionRequested, object: nil)
        nc.addObserver(self, selector: #selector(drawTestPatch), name: .testBlurRequested, object: nil)
        nc.addObserver(self, selector: #selector(scanAndBlur), name: .rescanRequested, object: nil)
        nc.addObserver(self, selector: #selector(beginCustomAreaSelection), name: .selectCustomAreaRequested, object: nil)
        nc.addObserver(self, selector: #selector(clearCustomAreas), name: .clearCustomAreasRequested, object: nil)
        nc.addObserver(self, selector: #selector(onTelemetry(_:)), name: .liveTelemetryUpdated, object: nil)
    }

    @objc private func onTelemetry(_ note: Notification) {
        if let t = note.userInfo?["telemetry"] as? LiveTelemetry {
            clearAreasMenuItem?.isHidden = (t.customAreaCount == 0)
            clearAreasMenuItem?.title = "Clear Custom Areas (\(t.customAreaCount))"
        }
    }

    private func setupGlobalHotkey() {
        // ⌘⇧P (35) = Pause/Resume, ⌘⇧B (11) = Blur Area on Screen, ⌘⇧X (7) = Clear Custom Areas
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags == [.command, .shift] else { return }
            if code == 35 {
                Task { @MainActor [weak self] in self?.togglePrivacy() }
            } else if code == 11 {
                Task { @MainActor [weak self] in self?.beginCustomAreaSelection() }
            } else if code == 7 {
                Task { @MainActor [weak self] in self?.clearCustomAreas() }
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let code = event.keyCode
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // Guarantee ⌘Q (keyCode 12) always quits immediately even if a sheet or borderless window is key!
            if flags == [.command] && code == 12 {
                NSApp.terminate(nil)
                return nil
            }
            guard flags == [.command, .shift] else { return event }
            if code == 35 {
                Task { @MainActor [weak self] in self?.togglePrivacy() }
                return nil
            } else if code == 11 {
                Task { @MainActor [weak self] in self?.beginCustomAreaSelection() }
                return nil
            } else if code == 7 {
                Task { @MainActor [weak self] in self?.clearCustomAreas() }
                return nil
            }
            return event
        }
    }

    @objc private func beginCustomAreaSelection() {
        if !overlay.isEnabled {
            enableLivePrivacy()
        }
        areaSelector.beginSelection { [weak self] rect, displayID in
            self?.tracker.addCustomBlurArea(rect: rect, displayID: displayID)
        }
    }

    @objc private func clearCustomAreas() {
        tracker.clearCustomBlurAreas()
    }

    private func enableLivePrivacy() {
        overlay.setEnabled(true)
        tracker.start()
        toggleMenuItem?.state = .on
        toggleMenuItem?.title = "Pause ScreenPrivacy"
        updateStatusIcon(active: true)
        NotificationCenter.default.post(
            name: .protectionStateChanged,
            object: nil,
            userInfo: ["active": true]
        )
    }

    private func disableLivePrivacy() {
        overlay.setEnabled(false)
        tracker.stop()
        overlay.clearAll()
        toggleMenuItem?.state = .off
        toggleMenuItem?.title = "Resume ScreenPrivacy"
        updateStatusIcon(active: false)
        NotificationCenter.default.post(
            name: .protectionStateChanged,
            object: nil,
            userInfo: ["active": false]
        )
    }

    @objc private func togglePrivacy() {
        if overlay.isEnabled {
            disableLivePrivacy()
        } else {
            enableLivePrivacy()
        }
    }

    private lazy var menuBarLogoImage: NSImage? = {
        let sourceImage: NSImage?
        if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
           let loaded = NSImage(contentsOf: url) {
            sourceImage = loaded
        } else {
            sourceImage = NSApp.applicationIconImage
        }
        guard let sourceImage else { return nil }

        let targetSize = NSSize(width: 18, height: 18)
        let rendered = NSImage(size: targetSize, flipped: false) { rect in
            let inset = rect.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: inset, xRadius: 4.5, yRadius: 4.5)
            NSGraphicsContext.current?.imageInterpolation = .high
            path.addClip()
            sourceImage.draw(in: inset, from: .zero, operation: .sourceOver, fraction: 1.0)
            NSColor.white.withAlphaComponent(0.18).setStroke()
            path.lineWidth = 0.5
            path.stroke()
            return true
        }
        rendered.isTemplate = false
        return rendered
    }()

    private func updateStatusIcon(active: Bool) {
        if let button = statusItem?.button {
            if let logo = menuBarLogoImage {
                button.image = logo
            } else {
                button.image = NSImage(
                    systemSymbolName: active ? "eye.slash.fill" : "eye.fill",
                    accessibilityDescription: "ScreenPrivacy"
                )
            }
            button.alphaValue = active ? 1.0 : 0.42
            button.toolTip = active
                ? "ScreenPrivacy Active (⌘⇧P to pause)"
                : "ScreenPrivacy Paused (⌘⇧P to resume)"
        }
    }

    @objc private func settingsChanged() {
        applyOverlaySettings()
        if overlay.isEnabled {
            tracker.performFullRescan()
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(active: overlay.isEnabled)

        let menu = NSMenu()

        let toggleItem = NSMenuItem(
            title: overlay.isEnabled ? "Pause ScreenPrivacy" : "Resume ScreenPrivacy",
            action: #selector(toggleOverlay),
            keyEquivalent: "P"
        )
        toggleItem.keyEquivalentModifierMask = [.command, .shift]
        toggleItem.state = overlay.isEnabled ? .on : .off
        toggleItem.target = self
        menu.addItem(toggleItem)
        self.toggleMenuItem = toggleItem

        let areaItem = NSMenuItem(
            title: "Blur Area on Screen…",
            action: #selector(beginCustomAreaSelection),
            keyEquivalent: "B"
        )
        areaItem.keyEquivalentModifierMask = [.command, .shift]
        areaItem.target = self
        menu.addItem(areaItem)

        let clearItem = NSMenuItem(
            title: "Clear Custom Areas",
            action: #selector(clearCustomAreas),
            keyEquivalent: "X"
        )
        clearItem.keyEquivalentModifierMask = [.command, .shift]
        clearItem.target = self
        clearItem.isHidden = true
        menu.addItem(clearItem)
        self.clearAreasMenuItem = clearItem

        menu.addItem(.separator())

        // Dynamic Saved Profiles submenu
        let profilesParent = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        let pSubmenu = NSMenu()
        profilesParent.submenu = pSubmenu
        self.profilesSubmenu = pSubmenu
        menu.addItem(profilesParent)

        // Style submenu
        let styleParent = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
        let styleSubmenu = NSMenu()
        for style in BlurStyle.allCases {
            let item = NSMenuItem(title: style.displayName, action: #selector(selectStyle(_:)), keyEquivalent: "")
            item.representedObject = style.rawValue
            item.state = (style == settings.blurStyle) ? .on : .off
            item.target = self
            styleSubmenu.addItem(item)
            styleMenuItems[style] = item
        }
        styleParent.submenu = styleSubmenu
        menu.addItem(styleParent)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let extItem = NSMenuItem(title: "Chrome Extension Setup…", action: #selector(openExtensionSetup), keyEquivalent: "")
        extItem.target = self
        menu.addItem(extItem)

        let aboutItem = NSMenuItem(title: "About ScreenPrivacy", action: #selector(openAbout), keyEquivalent: "")
        aboutItem.target = self
        menu.addItem(aboutItem)

        let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        self.checkUpdatesMenuItem = updateItem

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit ScreenPrivacy", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
        applyOverlaySettings()
    }

    @objc private func selectProfileFromMenu(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? UUID {
            settings.selectProfile(id: id)
        }
    }

    @objc private func selectStyle(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String, let style = BlurStyle(rawValue: raw) {
            settings.blurStyle = style
        }
    }

    @objc private func toggleOverlay(_ sender: NSMenuItem) { togglePrivacy() }

    @objc private func drawTestPatch() {
        if !overlay.isEnabled { enableLivePrivacy() }
        tracker.showTestPatch(duration: 3.0)
    }

    @objc private func scanAndBlur() {
        if !overlay.isEnabled { enableLivePrivacy() }
        tracker.performFullRescan()
    }

    @objc private func openSettings() { settingsWindow.show() }

    @objc private func openAbout() {
        settingsWindow.show()
        NotificationCenter.default.post(name: .showAboutRequested, object: nil)
    }

    @objc private func openExtensionSetup() {
        settingsWindow.show()
        NotificationCenter.default.post(name: .showExtensionSetupRequested, object: nil)
    }

    @objc private func checkForUpdates() {
        settingsWindow.show()
        NotificationCenter.default.post(name: .showUpdatesRequested, object: nil)
        UpdateChecker.shared.checkForUpdates(userInitiated: true)
    }
}

@main
enum Main {
    @MainActor
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())

        if Diagnostics.run(args) {
            if args.contains("--self-test") || args.contains("--benchmark") { return }
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            app.run()
            return
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
