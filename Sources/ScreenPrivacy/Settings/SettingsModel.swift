import AppKit
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let toggleProtectionRequested = Notification.Name("ScreenPrivacy.toggleProtectionRequested")
    static let testBlurRequested = Notification.Name("ScreenPrivacy.testBlurRequested")
    static let protectionStateChanged = Notification.Name("ScreenPrivacy.protectionStateChanged")
    static let rescanRequested = Notification.Name("ScreenPrivacy.rescanRequested")
    static let selectCustomAreaRequested = Notification.Name("ScreenPrivacy.selectCustomAreaRequested")
    static let clearCustomAreasRequested = Notification.Name("ScreenPrivacy.clearCustomAreasRequested")
    static let showAboutRequested = Notification.Name("ScreenPrivacy.showAboutRequested")
    static let showExtensionSetupRequested = Notification.Name("ScreenPrivacy.showExtensionSetupRequested")
    static let showUpdatesRequested = Notification.Name("ScreenPrivacy.showUpdatesRequested")
}

enum ControlPanelTab: String, CaseIterable, Identifiable {
    case redact
    case apps
    case browser
    case profiles
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .redact: return "Redact"
        case .apps: return "Apps"
        case .browser: return "Browser"
        case .profiles: return "Profiles"
        case .settings: return "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .redact: return "eye.slash"
        case .apps: return "macwindow"
        case .browser: return "globe"
        case .profiles: return "square.stack.3d.up"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct RunningAppItem: Identifiable, Equatable {
    let name: String
    let icon: NSImage?
    var id: String { name.lowercased() }

    static func == (lhs: RunningAppItem, rhs: RunningAppItem) -> Bool {
        lhs.id == rhs.id
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    /// Optional Chrome Web Store URL once published (leave nil while using unpacked OSS distribution).
    static let publishedChromeWebStoreURL: URL? = nil

    private let store = SettingsStore.shared
    private let permissions = PermissionsManager()
    private var permissionTimer: Timer?

    @Published var selectedTab: ControlPanelTab = .redact
    @Published var isProtectionActive: Bool = true
    @Published var isBrowserConnected: Bool = LocalBridgeServer.shared.isExtensionConnected
    @Published var showBrowserInstallSheet: Bool = false
    @Published var showAboutSheet: Bool = false
    @Published var showNerdStats: Bool = false
    @Published var showMoreCategories: Bool = false
    @Published var copiedExtensionsURL: Bool = false
    @Published var copiedPairingToken: Bool = false

    // Saved Profiles
    @Published var profiles: [PrivacyProfile]
    @Published var activeProfileID: UUID
    @Published var isCreatingProfile: Bool = false
    @Published var newProfileName: String = ""
    @Published var renamingProfileID: UUID?
    @Published var renameText: String = ""

    // App Scope Filtering
    @Published var appFilterMode: AppFilterMode
    @Published var excludedApps: [String]
    @Published var includedApps: [String]
    @Published var newAppNameInput: String = ""
    @Published var runningApps: [RunningAppItem] = []

    // Custom Regex builder
    @Published var customRegexes: [CustomRegexRule]
    @Published var newRegexName: String = ""
    @Published var newRegexPattern: String = ""
    @Published var newRegexIgnoreCase: Bool = true
    @Published var regexSampleTest: String = ""

    @Published var telemetry = LiveTelemetry(
        activePatches: 0,
        axPatchCount: 0,
        ocrPatchCount: 0,
        customAreaCount: 0,
        isHighRefresh: false,
        targetFPS: 12,
        isStreamingOCR: false,
        lastOCRMs: 0,
        protectedApps: []
    )

    @Published var terms: [String]
    @Published var newTermInput: String = ""
    @Published var enabled: Set<SensitiveCategory>
    @Published var textInImagesEnabled: Bool
    @Published var blurStyle: BlurStyle
    @Published var blurIntensity: Double
    @Published var hoverRevealEnabled: Bool
    @Published var hoverRevealDelay: Double
    @Published var matchInsideWords: Bool
    @Published var includeInScreenShare: Bool
    @Published var hideBrowserTabNames: Bool
    @Published var hideBrowserTabIcons: Bool
    @Published var hideBrowserAddressBar: Bool
    @Published var checkForUpdatesAutomatically: Bool
    @Published var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)

    @Published var isAccessibilityTrusted: Bool
    @Published var isScreenRecordingAuthorized: Bool
    @Published var isRequestingScreenRecording = false

    let appLogo: NSImage? = {
        if let url = Bundle.main.url(forResource: "logo", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            return img
        }
        return NSApp.applicationIconImage
    }()

    var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2.0"
    }

    var needsPermissions: Bool {
        !isScreenRecordingAuthorized || !isAccessibilityTrusted
    }

    var activeProfileName: String {
        profiles.first(where: { $0.id == activeProfileID })?.name ?? "Default"
    }

    var activeAppFilterSummary: String {
        AppFilterConfig(mode: appFilterMode, excludedApps: excludedApps, includedApps: includedApps).summaryLabel
    }

    var appsTabBadgeText: String? {
        switch appFilterMode {
        case .allExceptExcluded:
            return excludedApps.isEmpty ? nil : "-\(excludedApps.count)"
        case .browsersOnly:
            return "Web"
        case .onlyIncluded:
            return "\(includedApps.count)"
        }
    }

    var maskedPairingTokenPreview: String {
        let token = LocalBridgeServer.shared.pairingToken
        guard token.count >= 8 else { return "••••••••" }
        return "\(token.prefix(4))••••••••••••\(token.suffix(4))"
    }

    var browserExtensionFolderURL: URL {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("BrowserExtension"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("BrowserExtension")
        if FileManager.default.fileExists(atPath: cwdCandidate.path) {
            return cwdCandidate
        }
        var dir = Bundle.main.bundleURL.deletingLastPathComponent()
        for _ in 0..<5 {
            let candidate = dir.appendingPathComponent("BrowserExtension")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }
        return Bundle.main.bundleURL
    }

    var newRegexValidationError: String? {
        let trimmed = newRegexPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        return CustomRegexRule.validate(trimmed)
    }

    var canAddRegex: Bool {
        let trimmed = newRegexPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && CustomRegexRule.validate(trimmed) == nil
    }

    var liveRegexPreviewMatches: [String] {
        let trimmed = newRegexPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !regexSampleTest.isEmpty else { return [] }
        let opts: NSRegularExpression.Options = newRegexIgnoreCase ? [.caseInsensitive] : []
        guard let rx = try? NSRegularExpression(pattern: trimmed, options: opts) else { return [] }
        let full = NSRange(regexSampleTest.startIndex..., in: regexSampleTest)
        var hits: [String] = []
        rx.enumerateMatches(in: regexSampleTest, options: [], range: full) { res, _, _ in
            guard let res, res.range.length > 0, let r = Range(res.range, in: regexSampleTest) else { return }
            hits.append(String(regexSampleTest[r]))
        }
        return hits
    }

    init(initialTab: ControlPanelTab = .redact, demoMode: Bool = false) {
        self.selectedTab = initialTab
        if demoMode {
            let defaultID = UUID()
            let presID = UUID()
            let browserID = UUID()
            let demoTerms = ["Alex Rivera", "alex@acme.io", "Acme Corp", "ORD-98412"]
            let demoCats: Set<SensitiveCategory> = [.userTerm, .email, .secret, .creditCard, .iban, .currency, .phone]
            let demoRegexes = [CustomRegexRule(name: "Order ID", pattern: #"ORD-\d{4,}"#, isCaseInsensitive: true)]

            self.profiles = [
                PrivacyProfile(
                    id: defaultID,
                    name: "Default",
                    userTerms: ["Alex Rivera", "alex@acme.io"],
                    enabledCategories: [.userTerm, .email, .secret, .creditCard],
                    blurStyle: .blur
                ),
                PrivacyProfile(
                    id: presID,
                    name: "Presentation",
                    userTerms: demoTerms,
                    customRegexes: demoRegexes,
                    enabledCategories: demoCats,
                    blurStyle: .blur,
                    blurIntensity: 24,
                    hideBrowserTabNames: true,
                    hideBrowserTabIcons: true,
                    hideBrowserAddressBar: true,
                    appFilterMode: .allExceptExcluded,
                    excludedApps: ["Notes", "Spotify"]
                ),
                PrivacyProfile(
                    id: browserID,
                    name: "Browser Only",
                    userTerms: demoTerms,
                    enabledCategories: demoCats,
                    blurStyle: .blur,
                    hideBrowserTabNames: true,
                    hideBrowserTabIcons: true,
                    hideBrowserAddressBar: true,
                    appFilterMode: .browsersOnly
                )
            ]
            self.activeProfileID = presID
            self.isProtectionActive = true
            self.isBrowserConnected = true
            self.appFilterMode = .allExceptExcluded
            self.excludedApps = ["Notes", "Spotify"]
            self.includedApps = ["Google Chrome", "Slack"]
            self.terms = demoTerms
            self.customRegexes = demoRegexes
            self.enabled = demoCats
            self.textInImagesEnabled = true
            self.blurStyle = .blur
            self.blurIntensity = 24
            self.hoverRevealEnabled = true
            self.hoverRevealDelay = 0.45
            self.matchInsideWords = true
            self.includeInScreenShare = true
            self.hideBrowserTabNames = true
            self.hideBrowserTabIcons = true
            self.hideBrowserAddressBar = true
            self.checkForUpdatesAutomatically = true
            self.isAccessibilityTrusted = true
            self.isScreenRecordingAuthorized = true

            let sampleNames = ["Finder", "Google Chrome", "Notes", "Safari", "Slack", "Spotify", "Terminal", "Xcode"]
            self.runningApps = sampleNames.map { name in
                let paths = [
                    "/Applications/\(name).app",
                    "/System/Applications/\(name).app",
                    "/System/Applications/Utilities/\(name).app",
                    "/System/Library/CoreServices/\(name).app"
                ]
                let icon = paths.first(where: { FileManager.default.fileExists(atPath: $0) })
                    .map { NSWorkspace.shared.icon(forFile: $0) }
                return RunningAppItem(name: name, icon: icon)
            }
            return
        }

        if !store.scrollPredictionEnabled { store.scrollPredictionEnabled = true }

        self.profiles = store.profiles
        self.activeProfileID = store.activeProfileID
        self.appFilterMode = store.appFilterMode
        self.excludedApps = store.excludedApps
        self.includedApps = store.includedApps
        self.terms = store.userTerms
        self.customRegexes = store.customRegexes
        var currentEnabled = store.enabledCategories
        if !store.userTerms.isEmpty && !currentEnabled.contains(.userTerm) {
            currentEnabled.insert(.userTerm)
            store.enabledCategories = currentEnabled
        }
        self.enabled = currentEnabled
        self.textInImagesEnabled = store.ocrFallbackEnabled
        self.blurStyle = store.blurStyle
        self.blurIntensity = store.blurIntensity
        self.hoverRevealEnabled = store.hoverRevealEnabled
        self.hoverRevealDelay = store.hoverRevealDelay
        self.matchInsideWords = store.matchInsideWords
        self.includeInScreenShare = store.includeInScreenShare
        self.hideBrowserTabNames = store.hideBrowserTabNames
        self.hideBrowserTabIcons = store.hideBrowserTabIcons
        self.hideBrowserAddressBar = store.hideBrowserAddressBar
        self.checkForUpdatesAutomatically = store.checkForUpdatesAutomatically
        self.isAccessibilityTrusted = permissions.isAccessibilityTrusted
        self.isScreenRecordingAuthorized = permissions.isScreenRecordingAuthorized

        refreshRunningApps()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(onProtectionStateChanged(_:)), name: .protectionStateChanged, object: nil)
        nc.addObserver(self, selector: #selector(onTelemetryUpdated(_:)), name: .liveTelemetryUpdated, object: nil)
        nc.addObserver(self, selector: #selector(onExternalSettingsChanged), name: .settingsDidChange, object: nil)
        nc.addObserver(self, selector: #selector(onBridgeChanged), name: .browserBridgeStatusChanged, object: nil)
        nc.addObserver(self, selector: #selector(onShowAbout), name: .showAboutRequested, object: nil)
        nc.addObserver(self, selector: #selector(onShowExtensionSetup), name: .showExtensionSetupRequested, object: nil)
        nc.addObserver(self, selector: #selector(onShowUpdates), name: .showUpdatesRequested, object: nil)

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshPermissions()
            }
        }
    }

    @objc private func onShowAbout() {
        showBrowserInstallSheet = false
        showAboutSheet = true
    }

    @objc private func onShowExtensionSetup() {
        showAboutSheet = false
        showBrowserInstallSheet = true
    }

    @objc private func onShowUpdates() {
        showAboutSheet = false
        showBrowserInstallSheet = false
        selectedTab = .settings
    }

    func refreshPermissions() {
        let ax = permissions.isAccessibilityTrusted
        if ax != isAccessibilityTrusted { isAccessibilityTrusted = ax }

        let scPreflight = permissions.isScreenRecordingAuthorized
        if scPreflight && !isScreenRecordingAuthorized {
            isScreenRecordingAuthorized = true
            NotificationCenter.default.post(name: .screenRecordingPermissionGranted, object: nil)
        } else if !scPreflight && telemetry.isStreamingOCR {
            isScreenRecordingAuthorized = true
        }
    }

    @objc private func onBridgeChanged() {
        isBrowserConnected = LocalBridgeServer.shared.isExtensionConnected
        objectWillChange.send()
    }

    @objc private func onExternalSettingsChanged() {
        if profiles != store.profiles { profiles = store.profiles }
        if activeProfileID != store.activeProfileID { activeProfileID = store.activeProfileID }
        if appFilterMode != store.appFilterMode { appFilterMode = store.appFilterMode }
        if excludedApps != store.excludedApps { excludedApps = store.excludedApps }
        if includedApps != store.includedApps { includedApps = store.includedApps }
        if terms != store.userTerms { terms = store.userTerms }
        if customRegexes != store.customRegexes { customRegexes = store.customRegexes }
        if enabled != store.enabledCategories { enabled = store.enabledCategories }
        if textInImagesEnabled != store.ocrFallbackEnabled { textInImagesEnabled = store.ocrFallbackEnabled }
        if blurStyle != store.blurStyle { blurStyle = store.blurStyle }
        if abs(blurIntensity - store.blurIntensity) > 0.1 { blurIntensity = store.blurIntensity }
        if hoverRevealEnabled != store.hoverRevealEnabled { hoverRevealEnabled = store.hoverRevealEnabled }
        if abs(hoverRevealDelay - store.hoverRevealDelay) > 0.01 { hoverRevealDelay = store.hoverRevealDelay }
        if matchInsideWords != store.matchInsideWords { matchInsideWords = store.matchInsideWords }
        if hideBrowserTabNames != store.hideBrowserTabNames { hideBrowserTabNames = store.hideBrowserTabNames }
        if hideBrowserTabIcons != store.hideBrowserTabIcons { hideBrowserTabIcons = store.hideBrowserTabIcons }
        if hideBrowserAddressBar != store.hideBrowserAddressBar { hideBrowserAddressBar = store.hideBrowserAddressBar }
        if checkForUpdatesAutomatically != store.checkForUpdatesAutomatically {
            checkForUpdatesAutomatically = store.checkForUpdatesAutomatically
        }
    }

    @objc private func onProtectionStateChanged(_ note: Notification) {
        if let active = note.userInfo?["active"] as? Bool {
            isProtectionActive = active
        }
    }

    @objc private func onTelemetryUpdated(_ note: Notification) {
        if let t = note.userInfo?["telemetry"] as? LiveTelemetry {
            if t.isStreamingOCR && !isScreenRecordingAuthorized {
                isScreenRecordingAuthorized = true
            }
            if showNerdStats || t.customAreaCount != telemetry.customAreaCount {
                telemetry = t
            }
        }
    }

    // MARK: - Running Apps & App Filtering Actions

    func refreshRunningApps() {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var items: [RunningAppItem] = []

        for app in NSWorkspace.shared.runningApplications {
            guard app.activationPolicy == .regular, app.processIdentifier != selfPID else { continue }
            guard let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty else { continue }
            let key = name.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            items.append(RunningAppItem(name: name, icon: app.icon))
        }
        items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        runningApps = items
    }

    func icon(forAppNamed name: String) -> NSImage? {
        if let running = runningApps.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return running.icon
        }
        let appPaths = [
            "/Applications/\(name).app",
            "/System/Applications/\(name).app",
            "/System/Applications/Utilities/\(name).app"
        ]
        for path in appPaths where FileManager.default.fileExists(atPath: path) {
            return NSWorkspace.shared.icon(forFile: path)
        }
        return nil
    }

    var activeAppList: [String] {
        appFilterMode == .onlyIncluded ? includedApps : excludedApps
    }

    func isAppInActiveList(_ appName: String) -> Bool {
        activeAppList.contains { $0.caseInsensitiveCompare(appName) == .orderedSame }
    }

    func toggleAppInActiveList(_ appName: String) {
        if isAppInActiveList(appName) {
            removeAppFromActiveList(appName)
        } else {
            addAppToActiveList(appName)
        }
    }

    func addAppToActiveList(_ rawName: String) {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if appFilterMode == .onlyIncluded {
            guard !includedApps.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
            includedApps.append(trimmed)
            store.includedApps = includedApps
        } else {
            guard !excludedApps.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
            excludedApps.append(trimmed)
            store.excludedApps = excludedApps
        }
    }

    func addAppFromInput() {
        let raw = newAppNameInput
        newAppNameInput = ""
        for piece in raw.split(separator: ",") {
            addAppToActiveList(String(piece))
        }
    }

    func removeAppFromActiveList(_ appName: String) {
        if appFilterMode == .onlyIncluded {
            includedApps.removeAll { $0.caseInsensitiveCompare(appName) == .orderedSame }
            store.includedApps = includedApps
        } else {
            excludedApps.removeAll { $0.caseInsensitiveCompare(appName) == .orderedSame }
            store.excludedApps = excludedApps
        }
    }

    func clearActiveAppList() {
        if appFilterMode == .onlyIncluded {
            includedApps.removeAll()
            store.includedApps = []
        } else {
            excludedApps.removeAll()
            store.excludedApps = []
        }
    }

    func addCommonBrowsersToIncluded() {
        let installedBrowsers = ["Google Chrome", "Safari", "Arc", "Brave Browser", "Microsoft Edge", "Firefox"]
            .filter { name in
                runningApps.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                    || FileManager.default.fileExists(atPath: "/Applications/\(name).app")
                    || FileManager.default.fileExists(atPath: "/System/Applications/\(name).app")
            }
        let toAdd = installedBrowsers.isEmpty ? ["Google Chrome", "Safari"] : installedBrowsers
        for b in toAdd {
            addAppToActiveList(b)
        }
    }

    func pickApplicationsFromPanel() {
        let panel = NSOpenPanel()
        panel.title = appFilterMode == .onlyIncluded ? "Choose Apps to Protect" : "Choose Apps to Exclude"
        panel.prompt = appFilterMode == .onlyIncluded ? "Include" : "Exclude"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let bundleName = (Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleName") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = url.deletingPathExtension().lastPathComponent
            let resolved = (bundleName?.isEmpty == false) ? bundleName! : displayName
            addAppToActiveList(resolved)
        }
    }

    func commitAppFilterMode() {
        store.appFilterMode = appFilterMode
        refreshRunningApps()
    }

    // MARK: - Profile Actions

    func selectProfile(_ profile: PrivacyProfile) {
        renamingProfileID = nil
        isCreatingProfile = false
        store.selectProfile(id: profile.id)
    }

    func createNewProfile() {
        let name = newProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        newProfileName = ""
        isCreatingProfile = false
        store.createProfile(name: name.isEmpty ? "New Profile" : name, copyCurrent: true)
    }

    func beginRename(_ profile: PrivacyProfile) {
        isCreatingProfile = false
        renamingProfileID = profile.id
        renameText = profile.name
    }

    func commitRename() {
        if let id = renamingProfileID {
            store.renameProfile(id: id, newName: renameText)
        }
        renamingProfileID = nil
        renameText = ""
    }

    func duplicateProfile(_ profile: PrivacyProfile) { store.duplicateProfile(id: profile.id) }
    func deleteProfile(_ profile: PrivacyProfile) { store.deleteProfile(id: profile.id) }

    func profileSummary(_ profile: PrivacyProfile) -> String {
        var parts: [String] = [profile.appFilterConfig.summaryLabel]
        if !profile.userTerms.isEmpty {
            parts.append("\(profile.userTerms.count) word\(profile.userTerms.count == 1 ? "" : "s")")
        }
        var chromeBits: [String] = []
        if profile.hideBrowserTabNames { chromeBits.append("tabs") }
        if profile.hideBrowserTabIcons { chromeBits.append("icons") }
        if profile.hideBrowserAddressBar { chromeBits.append("URL") }
        if !chromeBits.isEmpty {
            parts.append("Hides " + chromeBits.joined(separator: " & "))
        }
        parts.append(profile.blurStyle.displayName)
        return parts.joined(separator: " · ")
    }

    // MARK: - Custom Regex Actions

    func addCustomRegex() {
        let pattern = newRegexPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CustomRegexRule.validate(pattern) == nil else { return }
        let label = newRegexName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rule = CustomRegexRule(
            name: label,
            pattern: pattern,
            isCaseInsensitive: newRegexIgnoreCase,
            isEnabled: true
        )
        customRegexes.append(rule)
        store.customRegexes = customRegexes
        newRegexName = ""
        newRegexPattern = ""
    }

    func toggleCustomRegex(_ rule: CustomRegexRule, enabled isOn: Bool) {
        guard let idx = customRegexes.firstIndex(where: { $0.id == rule.id }) else { return }
        customRegexes[idx].isEnabled = isOn
        store.customRegexes = customRegexes
    }

    func removeCustomRegex(_ rule: CustomRegexRule) {
        customRegexes.removeAll { $0.id == rule.id }
        store.customRegexes = customRegexes
    }

    // MARK: - Browser Extension Pairing & Setup Helpers

    func copyBridgePairingToken() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(LocalBridgeServer.shared.pairingToken, forType: .string)
        copiedPairingToken = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copiedPairingToken = false
        }
    }

    func regenerateBridgePairingToken() {
        _ = LocalBridgeServer.shared.regeneratePairingToken()
        copyBridgePairingToken()
    }

    func copyURLAndFocusBrowser() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("chrome://extensions", forType: .string)
        copiedExtensionsURL = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.copiedExtensionsURL = false
        }

        let candidateBundleIDs = [
            "com.google.Chrome",
            "company.thebrowser.Browser",
            "com.brave.Browser",
            "com.microsoft.edgemac",
            "org.chromium.Chromium"
        ]
        let running = NSWorkspace.shared.runningApplications
        if let activeBrowser = candidateBundleIDs.compactMap({ id in
            running.first(where: { $0.bundleIdentifier == id })
        }).first {
            activeBrowser.activate()
            return
        }
        for id in candidateBundleIDs {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration())
                break
            }
        }
    }

    func revealBrowserExtensionInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([browserExtensionFolderURL])
    }

    // MARK: - Core Actions

    func toggleProtection() { NotificationCenter.default.post(name: .toggleProtectionRequested, object: nil) }
    func requestTestBlur() { NotificationCenter.default.post(name: .testBlurRequested, object: nil) }
    func requestRescan() { NotificationCenter.default.post(name: .rescanRequested, object: nil) }
    func requestSelectCustomArea() { NotificationCenter.default.post(name: .selectCustomAreaRequested, object: nil) }
    func requestClearCustomAreas() { NotificationCenter.default.post(name: .clearCustomAreasRequested, object: nil) }

    func addTermsFromInput() {
        let raw = newTermInput
        newTermInput = ""
        let pieces = raw
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !pieces.isEmpty else { return }

        var existingLower = Set(terms.map { $0.lowercased() })
        var changed = false
        for p in pieces {
            if !existingLower.contains(p.lowercased()) {
                terms.append(p)
                existingLower.insert(p.lowercased())
                changed = true
            }
        }
        if changed {
            if !enabled.contains(.userTerm) {
                enabled.insert(.userTerm)
                store.enabledCategories = enabled
            }
            store.userTerms = terms
        }
    }

    func removeTerm(_ term: String) {
        terms.removeAll { $0 == term }
        store.userTerms = terms
    }

    func binding(for category: SensitiveCategory) -> Binding<Bool> {
        Binding(
            get: { self.enabled.contains(category) },
            set: { isOn in
                if isOn { self.enabled.insert(category) }
                else { self.enabled.remove(category) }
                self.store.enabledCategories = self.enabled
            }
        )
    }

    func commitTextInImages() {
        store.ocrFallbackEnabled = textInImagesEnabled
        if textInImagesEnabled && !isScreenRecordingAuthorized {
            requestScreenCapture()
        }
    }

    func commitStyle() { store.blurStyle = blurStyle }
    func commitIntensity() { store.blurIntensity = blurIntensity }
    func commitHoverReveal() {
        store.hoverRevealEnabled = hoverRevealEnabled
        store.hoverRevealDelay = hoverRevealDelay
    }
    func commitMatchInsideWords() { store.matchInsideWords = matchInsideWords }
    func commitIncludeInScreenShare() { store.includeInScreenShare = includeInScreenShare }
    func commitHideBrowserTabNames() { store.hideBrowserTabNames = hideBrowserTabNames }
    func commitHideBrowserTabIcons() { store.hideBrowserTabIcons = hideBrowserTabIcons }
    func commitHideBrowserAddressBar() { store.hideBrowserAddressBar = hideBrowserAddressBar }
    func commitCheckForUpdatesAutomatically() { store.checkForUpdatesAutomatically = checkForUpdatesAutomatically }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {}
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func requestAccessibility() {
        permissions.requestAccessibility()
        permissions.openAccessibilitySettings()
    }

    func requestScreenCapture() {
        isRequestingScreenRecording = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await self.permissions.requestScreenRecordingPrompt()
            self.isRequestingScreenRecording = false
            self.isScreenRecordingAuthorized = granted
            if granted {
                NotificationCenter.default.post(name: .screenRecordingPermissionGranted, object: nil)
            } else {
                self.permissions.openScreenRecordingSettings()
            }
        }
    }

    func revealAppInFinder() { permissions.revealAppInFinder() }
}
