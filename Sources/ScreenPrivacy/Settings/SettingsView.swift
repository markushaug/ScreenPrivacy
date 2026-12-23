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

// MARK: - Control Panel Tabs & Helper Types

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

// MARK: - ViewModel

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

    // MARK: - Browser Extension Easy Setup Helpers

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

// MARK: - Main Organized Tabbed Control Panel

struct SettingsView: View {
    @StateObject private var model: SettingsModel
    @ObservedObject private var updater = UpdateChecker.shared

    init(initialTab: ControlPanelTab = .redact, demoMode: Bool = false) {
        _model = StateObject(wrappedValue: SettingsModel(initialTab: initialTab, demoMode: demoMode))
    }

    private let primaryCategories: [SensitiveCategory] = [
        .email, .secret,
        .phone, .currency,
        .creditCard, .iban,
        .address, .ipAddress
    ]

    private let extraCategories: [SensitiveCategory] = [
        .url, .ssn,
        .personName, .organization,
        .place
    ]

    private var activeExtraCount: Int {
        extraCategories.filter { model.enabled.contains($0) }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 28)

            headerBar
                .padding(.horizontal, 22)
                .padding(.bottom, 12)

            tabBar
                .padding(.horizontal, 22)
                .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let update = updater.availableUpdate, !updater.isBannerDismissed {
                        updateAvailableBanner(update)
                    }

                    if model.needsPermissions {
                        permissionsNotice
                    }

                    switch model.selectedTab {
                    case .redact:
                        redactTabContent
                    case .apps:
                        appsTabContent
                    case .browser:
                        browserTabContent
                    case .profiles:
                        profilesTabContent
                    case .settings:
                        settingsTabContent
                    }
                }
                .padding(22)
            }

            Divider()

            footerBar
                .padding(.horizontal, 22)
                .padding(.vertical, 11)
        }
        .frame(minWidth: 540, idealWidth: 580, minHeight: 560, idealHeight: 620)
        .background(Color(NSColor.windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: model.selectedTab) { _, tab in
            if tab == .apps {
                model.refreshRunningApps()
            }
        }
        .sheet(isPresented: $model.showBrowserInstallSheet) {
            browserExtensionSheet
        }
        .sheet(isPresented: $model.showAboutSheet) {
            aboutSheet
        }
    }

    // MARK: - Header & Tab Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            if let logo = model.appLogo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("ScreenPrivacy")
                    .font(.system(size: 15.5, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isProtectionActive ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6.5, height: 6.5)
                    Text(model.isProtectionActive ? "Active · ⌘⇧P" : "Paused · ⌘⇧P")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            // Quick Profile Switcher Menu (available from every tab)
            Menu {
                ForEach(model.profiles) { profile in
                    Button {
                        model.selectProfile(profile)
                    } label: {
                        if profile.id == model.activeProfileID {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
                Divider()
                Button("Manage Profiles…") {
                    model.selectedTab = .profiles
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(model.activeProfileName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .opacity(0.6)
                }
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.055))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button {
                model.showBrowserInstallSheet = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isBrowserConnected ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 6, height: 6)
                    Text(model.isBrowserConnected ? "Synced" : "Chrome")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.05))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
                )
            }
            .buttonStyle(.plain)
            .help(model.isBrowserConnected ? "Chrome extension synced" : "Set up Chrome extension")

            Toggle("", isOn: Binding(
                get: { model.isProtectionActive },
                set: { _ in model.toggleProtection() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("Enable ScreenPrivacy")
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(ControlPanelTab.allCases) { tab in
                let isSelected = (model.selectedTab == tab)
                Button {
                    model.selectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        Text(tab.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        if tab == .apps, let badge = model.appsTabBadgeText {
                            Text(badge)
                                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule()
                                        .fill(isSelected ? Color.primary.opacity(0.12) : Color.primary.opacity(0.08))
                                )
                        }
                        if tab == .browser && model.isBrowserConnected {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6.5)
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color(NSColor.controlBackgroundColor) : Color.clear)
                            .shadow(color: isSelected ? Color.black.opacity(0.07) : Color.clear, radius: 1.5, y: 0.5)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(isSelected ? Color.primary.opacity(0.08) : Color.clear, lineWidth: 0.5)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    // MARK: - Setup & Update Banners

    private func updateAvailableBanner(_ update: AppUpdateInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("ScreenPrivacy v\(update.version) is available")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Signed & verified via GitHub Releases (current: v\(updater.currentVersion)).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Notes") {
                NSWorkspace.shared.open(update.releaseURL)
            }
            .controlSize(.small)

            Button("Install & Relaunch") {
                updater.downloadAndInstall(update)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                updater.isBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss update banner")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
                )
        )
    }

    private var permissionsNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Allow access so ScreenPrivacy can hide text, URL bars, and images across your apps.")
                .font(.system(size: 12.5, weight: .medium))

            HStack(spacing: 8) {
                if !model.isScreenRecordingAuthorized {
                    Button(model.isRequestingScreenRecording ? "Opening…" : "Allow Screen Access") {
                        model.requestScreenCapture()
                    }
                    .controlSize(.small)
                }
                if !model.isAccessibilityTrusted {
                    Button("Allow App Access") {
                        model.requestAccessibility()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .quietSectionSurface()
    }

    // MARK: - Tab 1: Redact (Words, Images/Areas, Auto-Detect)

    private var redactTabContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            wordsSection
            imagesAndAreasSection
            autoHideSection
        }
    }

    private var wordsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Words to Hide")

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    TextField("Add name, email, client, or word…", text: $model.newTermInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .onSubmit { model.addTermsFromInput() }

                    if !model.newTermInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Add") { model.addTermsFromInput() }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(NSColor.textBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                )

                if model.terms.isEmpty {
                    Text("Type any word, name, or project above and press Return.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    ChipFlowLayout(spacing: 7) {
                        ForEach(model.terms, id: \.self) { term in
                            HStack(spacing: 6) {
                                Text(term)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.primary)
                                Button {
                                    model.removeTerm(term)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 15, height: 15)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(term)")
                            }
                            .padding(.leading, 10)
                            .padding(.trailing, 6)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.055))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                                    )
                            )
                        }
                    }
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var imagesAndAreasSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Images & Screen Areas")

            VStack(alignment: .leading, spacing: 11) {
                Toggle("Text inside images, PDFs & screenshots", isOn: $model.textInImagesEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13))
                    .onChange(of: model.textInImagesEnabled) { _, _ in model.commitTextInImages() }

                HStack(spacing: 24) {
                    Toggle("Faces in photos & videos", isOn: model.binding(for: .face))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13))

                    Toggle("QR codes & barcodes", isOn: model.binding(for: .qrCode))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13))
                }

                Divider()
                    .opacity(0.6)

                HStack(spacing: 10) {
                    Button {
                        model.requestSelectCustomArea()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.viewfinder")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("Blur Area on Screen")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                    }
                    .controlSize(.regular)

                    Text("⌘⇧B")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.secondary)

                    Spacer()

                    if model.telemetry.customAreaCount > 0 {
                        Text("\(model.telemetry.customAreaCount) pinned")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Button("Clear") { model.requestClearCustomAreas() }
                            .controlSize(.small)
                    } else {
                        Text("Pin over any chart, photo, or widget")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var autoHideSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Auto-Detect")

            VStack(alignment: .leading, spacing: 11) {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), alignment: .leading),
                        GridItem(.flexible(), alignment: .leading)
                    ],
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(primaryCategories, id: \.self) { category in
                        Toggle(category.displayName, isOn: model.binding(for: category))
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13))
                    }
                }

                Divider()
                    .opacity(0.6)

                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        model.showMoreCategories.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: model.showMoreCategories ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .frame(width: 10)
                        Text(activeExtraCount > 0 ? "More (\(activeExtraCount) on)" : "More categories")
                            .font(.system(size: 12.5))
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if model.showMoreCategories {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), alignment: .leading),
                            GridItem(.flexible(), alignment: .leading)
                        ],
                        alignment: .leading,
                        spacing: 10
                    ) {
                        ForEach(extraCategories, id: \.self) { category in
                            Toggle(category.displayName, isOn: model.binding(for: category))
                                .toggleStyle(.checkbox)
                                .font(.system(size: 13))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    // MARK: - Tab 2: Apps (Include / Exclude / Browsers Only)

    private var appsTabContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Protection Scope")

                VStack(alignment: .leading, spacing: 11) {
                    Picker("Protection Scope", selection: $model.appFilterMode) {
                        ForEach(AppFilterMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: model.appFilterMode) { _, _ in model.commitAppFilterMode() }

                    Text(scopeDescription)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .quietSectionSurface()
            }

            if model.appFilterMode == .browsersOnly {
                browsersOnlyInfoCard
            } else {
                appFilterListCard
                runningAppsPickerCard
            }
        }
    }

    private var scopeDescription: String {
        switch model.appFilterMode {
        case .allExceptExcluded:
            return "Protects every macOS app and browser except apps you exclude below."
        case .browsersOnly:
            return "Protects web browsers only (Chrome, Brave, Arc, Edge, Safari, Firefox). All other macOS apps stay untouched."
        case .onlyIncluded:
            return "Only protects the apps you add below. All other macOS apps and browsers are ignored."
        }
    }

    private var browsersOnlyInfoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary.opacity(0.75))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browser-Only Protection Active")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Saved to profile \"\(model.activeProfileName)\". Native macOS apps like Xcode, Terminal, Notes, and Finder are completely skipped.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Divider().opacity(0.6)

            HStack {
                Text("Supported: Chrome, Brave, Arc, Edge, Safari, Firefox, Vivaldi, Opera, Zen, Orion")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Browser Options →") {
                    model.selectedTab = .browser
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .quietSectionSurface()
    }

    private var appFilterListCard: some View {
        let isInclude = (model.appFilterMode == .onlyIncluded)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(isInclude ? "Included Apps" : "Excluded Apps")
                Spacer()
                if !model.activeAppList.isEmpty {
                    Button("Clear") {
                        model.clearActiveAppList()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    TextField(
                        isInclude ? "Add app name (e.g. Google Chrome, Slack)…" : "Exclude app name (e.g. Notes, Spotify)…",
                        text: $model.newAppNameInput
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .onSubmit { model.addAppFromInput() }

                    if !model.newAppNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Add") { model.addAppFromInput() }
                            .controlSize(.small)
                    }

                    Button("Choose App…") {
                        model.pickApplicationsFromPanel()
                    }
                    .controlSize(.small)

                    if isInclude {
                        Button("+ Browsers") {
                            model.addCommonBrowsersToIncluded()
                        }
                        .controlSize(.small)
                        .help("Add installed browsers to the include list")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(NSColor.textBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                )

                if model.activeAppList.isEmpty {
                    Text(
                        isInclude
                            ? "No apps selected yet — click any open app below or use Choose App… to start protecting specific apps."
                            : "No apps excluded — ScreenPrivacy is currently protecting every app on your Mac."
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                } else {
                    ChipFlowLayout(spacing: 7) {
                        ForEach(model.activeAppList, id: \.self) { appName in
                            HStack(spacing: 6) {
                                if let icon = model.icon(forAppNamed: appName) {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 15, height: 15)
                                }
                                Text(appName)
                                    .font(.system(size: 12.5))
                                Button {
                                    model.removeAppFromActiveList(appName)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 15, height: 15)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(appName)")
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 6)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.055))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                                    )
                            )
                        }
                    }
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var runningAppsPickerCard: some View {
        let isInclude = (model.appFilterMode == .onlyIncluded)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("Open Apps (Click to \(isInclude ? "Include" : "Exclude"))")
                Spacer()
                Button {
                    model.refreshRunningApps()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                        Text("Refresh")
                            .font(.system(size: 11.5))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if model.runningApps.isEmpty {
                Text("No other running applications detected.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .quietSectionSurface()
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 8
                ) {
                    ForEach(model.runningApps) { app in
                        let selected = model.isAppInActiveList(app.name)
                        Button {
                            model.toggleAppInActiveList(app.name)
                        } label: {
                            HStack(spacing: 8) {
                                if let icon = app.icon {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 18, height: 18)
                                } else {
                                    Image(systemName: "app")
                                        .frame(width: 18, height: 18)
                                }
                                Text(app.name)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: selected ? (isInclude ? "checkmark.circle.fill" : "minus.circle.fill") : "plus.circle")
                                    .font(.system(size: 13))
                                    .foregroundStyle(selected ? (isInclude ? Color.green : Color.orange) : Color.secondary.opacity(0.6))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(selected ? 0.16 : 0.06), lineWidth: 0.75)
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .quietSectionSurface()
            }
        }
    }

    // MARK: - Tab 3: Browser (Extension, Tabs & URL Bar)

    private var browserTabContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Chrome / Brave / Arc / Edge Extension")

                HStack(spacing: 12) {
                    Circle()
                        .fill(model.isBrowserConnected ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 9, height: 9)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.isBrowserConnected ? "Extension Connected & Synced" : "Extension Not Connected")
                            .font(.system(size: 13, weight: .semibold))
                        Text(
                            model.isBrowserConnected
                                ? "Syncing live over 127.0.0.1:49381 for zero-lag webpage scrolling and native tab hiding."
                                : "Install the open-source companion extension for native tab hiding and zero-lag webpage scrolling."
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button(model.isBrowserConnected ? "Setup…" : "Install Extension…") {
                        model.showBrowserInstallSheet = true
                    }
                    .controlSize(.small)
                }
                .padding(14)
                .quietSectionSurface()
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Tabs & URL Bar")

                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("Hide browser URL bar", isOn: $model.hideBrowserAddressBar)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13))
                            .onChange(of: model.hideBrowserAddressBar) { _, _ in model.commitHideBrowserAddressBar() }
                        Text("Locks cleanly onto the browser’s address bar across Chrome, Brave, Arc, Edge, Safari, and Firefox.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }

                    Divider().opacity(0.6)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 24) {
                            Toggle("Hide browser tab names", isOn: $model.hideBrowserTabNames)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 13))
                                .onChange(of: model.hideBrowserTabNames) { _, _ in model.commitHideBrowserTabNames() }

                            Toggle("Hide browser tab icons", isOn: $model.hideBrowserTabIcons)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 13))
                                .onChange(of: model.hideBrowserTabIcons) { _, _ in model.commitHideBrowserTabIcons() }
                        }

                        Text("Replaces all open tab titles with •••• and site favicons with a neutral dot natively inside the Chrome extension.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .quietSectionSurface()
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Extension Shortcuts")

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), alignment: .leading),
                        GridItem(.flexible(), alignment: .leading)
                    ],
                    spacing: 10
                ) {
                    shortcutRow("⌥⇧P", "Pause or resume")
                    shortcutRow("⌥⇧T", "Toggle tab names")
                    shortcutRow("⌥⇧B", "Draw scrolling blur box")
                    shortcutRow("⌥⇧C", "Click element to blur")
                }
                .padding(14)
                .quietSectionSurface()
            }
        }
    }

    private func shortcutRow(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 8) {
            Text(keys)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Tab 4: Profiles (Saved Presets)

    private var profilesTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                sectionTitle("Saved Profiles")
                Spacer()
                Button {
                    model.renamingProfileID = nil
                    model.isCreatingProfile.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("New Profile")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .controlSize(.small)
            }

            if model.isCreatingProfile {
                HStack(spacing: 8) {
                    TextField("Profile name (e.g. Client Demo, Streaming, Chrome Only)…", text: $model.newProfileName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .onSubmit { model.createNewProfile() }

                    Button("Create") { model.createNewProfile() }
                        .controlSize(.small)

                    Button("Cancel") {
                        model.isCreatingProfile = false
                        model.newProfileName = ""
                    }
                    .controlSize(.small)
                }
                .padding(12)
                .quietSectionSurface()
            }

            VStack(spacing: 8) {
                ForEach(model.profiles) { profile in
                    let isSelected = (profile.id == model.activeProfileID)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                                Text(model.profileSummary(profile))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Menu {
                                Button("Rename…") { model.beginRename(profile) }
                                Button("Duplicate") { model.duplicateProfile(profile) }
                                if model.profiles.count > 1 {
                                    Divider()
                                    Button("Delete", role: .destructive) { model.deleteProfile(profile) }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }

                        if model.renamingProfileID == profile.id {
                            HStack(spacing: 8) {
                                TextField("Profile name", text: $model.renameText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                    .onSubmit { model.commitRename() }
                                Button("Save") { model.commitRename() }
                                    .controlSize(.small)
                                Button("Cancel") { model.renamingProfileID = nil }
                                    .controlSize(.small)
                            }
                        }
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(NSColor.controlBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.07),
                                        lineWidth: isSelected ? 1.25 : 1
                                    )
                            )
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        model.selectProfile(profile)
                    }
                }
            }

            Text("Every change across Redact, Apps, Browser, and Settings saves automatically to \"\(model.activeProfileName)\".")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - Tab 5: Settings (Appearance, Custom Regex, Behavior)

    private var settingsTabContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Appearance")

                VStack(alignment: .leading, spacing: 12) {
                    Picker("Style", selection: $model.blurStyle) {
                        ForEach(BlurStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: model.blurStyle) { _, _ in model.commitStyle() }

                    if model.blurStyle != .bar {
                        HStack(spacing: 12) {
                            Text("Strength")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                            Slider(value: $model.blurIntensity, in: 6...50, step: 1)
                                .controlSize(.small)
                                .onChange(of: model.blurIntensity) { _, _ in model.commitIntensity() }
                        }
                    }

                    Toggle("Hold pointer on blur to peek", isOn: $model.hoverRevealEnabled)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13))
                        .onChange(of: model.hoverRevealEnabled) { _, _ in model.commitHoverReveal() }

                    if model.hoverRevealEnabled {
                        HStack(spacing: 10) {
                            Text("Peek delay")
                                .font(.system(size: 12.5))
                                .foregroundStyle(.secondary)
                            Slider(value: $model.hoverRevealDelay, in: 0.15...1.50, step: 0.05)
                                .controlSize(.small)
                                .onChange(of: model.hoverRevealDelay) { _, _ in model.commitHoverReveal() }
                            Text(String(format: "%.2fs", model.hoverRevealDelay))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                .padding(14)
                .quietSectionSurface()
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Custom Regular Expressions")

                VStack(alignment: .leading, spacing: 8) {
                    Text("Match custom IDs, customer numbers, or internal tokens across macOS apps and Chrome.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        TextField("Label (optional)", text: $model.newRegexName)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                            .frame(width: 135)

                        TextField("Pattern, e.g. ORD-\\d{4,}", text: $model.newRegexPattern)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .onSubmit { model.addCustomRegex() }

                        Button("Add") {
                            model.addCustomRegex()
                        }
                        .controlSize(.regular)
                        .disabled(!model.canAddRegex)
                    }

                    HStack(spacing: 12) {
                        Toggle("Ignore case", isOn: $model.newRegexIgnoreCase)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)

                        if let err = model.newRegexValidationError {
                            Text(err)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.red)
                        }
                        Spacer()
                    }

                    if !model.newRegexPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.newRegexValidationError == nil {
                        HStack(spacing: 8) {
                            TextField("Test sample text…", text: $model.regexSampleTest)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))

                            if !model.regexSampleTest.isEmpty {
                                let hits = model.liveRegexPreviewMatches
                                Text(hits.isEmpty ? "No match" : "Matches: \(hits.prefix(3).joined(separator: ", "))")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(hits.isEmpty ? Color.secondary : Color.green)
                                    .lineLimit(1)
                            }
                        }
                    }

                    if !model.customRegexes.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(model.customRegexes) { rule in
                                HStack(spacing: 8) {
                                    Toggle("", isOn: Binding(
                                        get: { rule.isEnabled },
                                        set: { model.toggleCustomRegex(rule, enabled: $0) }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()

                                    if !rule.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        Text(rule.name)
                                            .font(.system(size: 12.5, weight: .medium))
                                    }

                                    Text("/\(rule.pattern)/\(rule.isCaseInsensitive ? "i" : "")")
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)

                                    Spacer()

                                    Button {
                                        model.removeCustomRegex(rule)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 18, height: 18)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.primary.opacity(0.04))
                                )
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(14)
                .quietSectionSurface()
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("Behavior")

                VStack(alignment: .leading, spacing: 10) {
                    Toggle("Match hidden words inside domains & compound words", isOn: $model.matchInsideWords)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5))
                        .onChange(of: model.matchInsideWords) { _, _ in model.commitMatchInsideWords() }

                    Toggle("Visible in screen shares & screenshots", isOn: $model.includeInScreenShare)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12.5))
                        .onChange(of: model.includeInScreenShare) { _, _ in model.commitIncludeInScreenShare() }

                    Toggle("Start ScreenPrivacy at login", isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .quietSectionSurface()
            }

            updatesCard
        }
    }

    private var updatesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Updates (GitHub Releases)")

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version \(model.appVersion)")
                            .font(.system(size: 13, weight: .semibold))
                        Text(updateStatusText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(updateStatusIsError ? Color.red : Color.secondary)
                    }

                    Spacer()

                    switch updater.state {
                    case .checking, .verifying, .installing:
                        ProgressView()
                            .controlSize(.small)
                    case .downloading(let progress):
                        HStack(spacing: 8) {
                            ProgressView(value: progress)
                                .frame(width: 90)
                                .controlSize(.small)
                            Text("\(Int(progress * 100))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    case .available(let update):
                        HStack(spacing: 6) {
                            Button("Release Notes") {
                                NSWorkspace.shared.open(update.releaseURL)
                            }
                            .controlSize(.small)
                            Button("Install v\(update.version)") {
                                updater.downloadAndInstall(update)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    default:
                        Button("Check for Updates") {
                            updater.checkForUpdates(userInitiated: true)
                        }
                        .controlSize(.small)
                    }
                }

                Divider().opacity(0.6)

                Toggle("Automatically check GitHub Releases for updates", isOn: $model.checkForUpdatesAutomatically)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                    .onChange(of: model.checkForUpdatesAutomatically) { _, _ in
                        model.commitCheckForUpdatesAutomatically()
                    }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var updateStatusText: String {
        switch updater.state {
        case .idle:
            if let last = updater.lastCheckedAt {
                let fmt = RelativeDateTimeFormatter()
                fmt.unitsStyle = .short
                return "Last checked \(fmt.localizedString(for: last, relativeTo: Date())) · verifies SHA-256 & Apple signature"
            }
            return "Checks GitHub Releases (no telemetry) · verifies SHA-256 & Apple signature"
        case .checking:
            return "Checking GitHub Releases…"
        case .upToDate(let v):
            return "You’re up to date (v\(v))."
        case .available(let info):
            return "Update v\(info.version) ready to install."
        case .downloading:
            return "Downloading signed DMG from GitHub…"
        case .verifying:
            return "Verifying SHA-256 checksum and Apple code signature…"
        case .installing:
            return "Installing update and relaunching…"
        case .error(let msg):
            return msg
        }
    }

    private var updateStatusIsError: Bool {
        if case .error = updater.state { return true }
        return false
    }

    // MARK: - Chrome Extension Setup Sheet

    private var browserExtensionSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Chrome Extension Setup")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isBrowserConnected ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(model.isBrowserConnected ? "Connected & Synced" : "Waiting for Browser")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.isBrowserConnected ? .primary : .secondary)
                }
            }

            Text("Syncs your saved profiles, hidden words, custom regexes, and native tab hiding directly into Chrome, Brave, Arc, or Edge for zero-lag webpage scrolling.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)

            if let storeURL = SettingsModel.publishedChromeWebStoreURL {
                Button {
                    NSWorkspace.shared.open(storeURL)
                } label: {
                    HStack {
                        Image(systemName: "safari")
                        Text("Install from Chrome Web Store")
                            .fontWeight(.medium)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                    }
                    .padding(12)
                }
                .buttonStyle(.borderedProminent)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Quick Install")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    stepBadge("1")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open Extensions Page & Turn On \"Developer mode\"")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Copies chrome://extensions and switches to your browser — paste with ⌘L then ⌘V.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.copiedExtensionsURL ? "Copied ✓" : "Copy & Open Browser") {
                        model.copyURLAndFocusBrowser()
                    }
                    .controlSize(.small)
                }

                Divider()
                    .opacity(0.6)

                HStack(spacing: 10) {
                    stepBadge("2")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Drag This Folder Card Onto Chrome")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Or click \"Load unpacked\" in Chrome and pick BrowserExtension.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 10) {
                    HStack(spacing: 9) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.primary.opacity(0.75))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("BrowserExtension")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("Drag me directly onto chrome://extensions")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "hand.draw")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            )
                    )
                    .onDrag {
                        NSItemProvider(object: model.browserExtensionFolderURL as NSURL)
                    }

                    Button("Show in Finder") {
                        model.revealBrowserExtensionInFinder()
                    }
                    .controlSize(.regular)
                }
            }
            .padding(14)
            .quietSectionSurface()

            HStack {
                Spacer()
                Button("Done") {
                    model.showBrowserInstallSheet = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 485)
    }

    private func stepBadge(_ num: String) -> some View {
        Text(num)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .frame(width: 20, height: 20)
            .background(Color.primary.opacity(0.10), in: Circle())
    }

    // MARK: - About Sheet

    private var aboutSheet: some View {
        VStack(spacing: 14) {
            if let logo = model.appLogo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    )
            }

            VStack(spacing: 3) {
                Text("ScreenPrivacy")
                    .font(.system(size: 18, weight: .semibold))
                Text("Version \(model.appVersion)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Text("Real-time screen & browser redaction for macOS.\n100% on-device — zero cloud, zero telemetry, nothing ever leaves your Mac.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.horizontal, 12)

            HStack(spacing: 4) {
                Text("© Markus Haug ·")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let siteURL = URL(string: "https://haugmarkus.com") {
                    Link("haugmarkus.com", destination: siteURL)
                        .font(.system(size: 12, weight: .medium))
                }
                Text("·")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let repoURL = URL(string: "https://github.com/markushaug/ScreenPrivacy") {
                    Link("GitHub", destination: repoURL)
                        .font(.system(size: 12, weight: .medium))
                }
            }

            Divider()
                .padding(.vertical, 2)

            HStack(spacing: 8) {
                Button("Chrome Extension…") {
                    model.showAboutSheet = false
                    model.showBrowserInstallSheet = true
                }
                .controlSize(.small)

                Button("Check for Updates") {
                    model.showAboutSheet = false
                    model.selectedTab = .settings
                    updater.checkForUpdates(userInitiated: true)
                }
                .controlSize(.small)

                Spacer()

                Button("Close") {
                    model.showAboutSheet = false
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
            }
        }
        .padding(24)
        .frame(width: 390)
    }

    // MARK: - Quiet Footer

    private var footerBar: some View {
        HStack(spacing: 14) {
            Text("\(model.activeProfileName) · \(model.activeAppFilterSummary)")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            Button {
                model.showAboutSheet = true
            } label: {
                Text("About")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Button {
                model.showNerdStats.toggle()
            } label: {
                Text("Stats for Nerds")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $model.showNerdStats, arrowEdge: .top) {
                nerdStatsPopover
            }
        }
    }

    private var nerdStatsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Stats for Nerds")
                .font(.system(size: 12.5, weight: .semibold))

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                nerdRow("Active blurs", "\(model.telemetry.activePatches) (AX \(model.telemetry.axPatchCount) · OCR \(model.telemetry.ocrPatchCount) · Pinned \(model.telemetry.customAreaCount))")
                nerdRow("App scope", model.activeAppFilterSummary)
                nerdRow("Browser bridge", model.isBrowserConnected ? "Connected (127.0.0.1:49381)" : "Waiting")
                nerdRow("Screen stream", model.telemetry.isStreamingOCR ? "Running" : "Off")
                nerdRow("Vision pass", model.telemetry.lastOCRMs > 0 ? "\(Int(model.telemetry.lastOCRMs)) ms" : "—")
                nerdRow("Tracking rate", "\(model.telemetry.targetFPS) Hz")
                nerdRow("Permissions", "Screen \(model.isScreenRecordingAuthorized ? "✓" : "✕") · App \(model.isAccessibilityTrusted ? "✓" : "✕")")
            }

            if !model.telemetry.protectedApps.isEmpty {
                let summary = model.telemetry.protectedApps
                    .map { "\($0.appName) (\($0.count))" }
                    .joined(separator: ", ")
                Text("Windows: \(summary)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Divider()

            HStack(spacing: 6) {
                Button("Test Blur") { model.requestTestBlur() }
                    .controlSize(.small)

                Button("Rescan") { model.requestRescan() }
                    .controlSize(.small)

                Button("Show in Finder") { model.revealAppInFinder() }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func nerdRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

// MARK: - Quiet Neutral Surface & Flow Layout

private struct QuietSectionSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                    )
            )
    }
}

private extension View {
    func quietSectionSurface() -> some View {
        modifier(QuietSectionSurface())
    }
}

private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 440
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = 0

        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > maxW && x > 0 {
                x = 0
                y += rowH + spacing
                rowH = 0
            }
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowH: CGFloat = 0

        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowH + spacing
                rowH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
    }
}
