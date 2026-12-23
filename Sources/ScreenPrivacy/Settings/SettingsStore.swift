import Foundation

extension Notification.Name {
    /// Posted whenever any setting or active profile changes, so the overlay, UI, and browser bridge refresh.
    static let settingsDidChange = Notification.Name("ScreenPrivacy.settingsDidChange")
}

/// Controls which apps ScreenPrivacy protects for the active profile.
enum AppFilterMode: String, CaseIterable, Codable, Sendable {
    /// Protect every macOS app and browser except apps in `excludedApps`.
    case allExceptExcluded
    /// Protect only web browsers (Chrome, Brave, Arc, Edge, Safari, Firefox, etc.); skip all other macOS apps.
    case browsersOnly
    /// Protect only the apps explicitly listed in `includedApps`.
    case onlyIncluded

    var displayName: String {
        switch self {
        case .allExceptExcluded: return "All Apps"
        case .browsersOnly: return "Browsers Only"
        case .onlyIncluded: return "Only Selected"
        }
    }
}

/// Value-type snapshot of app filtering rules safe to read from background AX / OCR queues.
struct AppFilterConfig: Equatable, Sendable {
    let mode: AppFilterMode
    let excludedApps: [String]
    let includedApps: [String]

    static let all = AppFilterConfig(mode: .allExceptExcluded, excludedApps: [], includedApps: [])

    func shouldProtect(appName: String) -> Bool {
        let normalized = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return mode == .allExceptExcluded
        }
        switch mode {
        case .allExceptExcluded:
            return !excludedApps.contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalized
            }
        case .browsersOnly:
            return AccessibilityScanner.isBrowserApp(ownerName: appName)
        case .onlyIncluded:
            return includedApps.contains {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalized
            }
        }
    }

    var summaryLabel: String {
        switch mode {
        case .allExceptExcluded:
            return excludedApps.isEmpty ? "All apps" : "All apps (-\(excludedApps.count))"
        case .browsersOnly:
            return "Browsers only"
        case .onlyIncluded:
            if includedApps.isEmpty { return "No apps selected" }
            return "\(includedApps.count) app\(includedApps.count == 1 ? "" : "s") only"
        }
    }
}

/// A user-saved privacy configuration profile.
/// Stores its own hidden words, auto-hide categories, app scope rules, browser toggles, and blur appearance.
struct PrivacyProfile: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var userTerms: [String]
    var customRegexes: [CustomRegexRule]
    var enabledCategories: Set<SensitiveCategory>
    var ocrFallbackEnabled: Bool
    var blurStyle: BlurStyle
    var blurIntensity: Double
    var hoverRevealEnabled: Bool
    var hideBrowserTabNames: Bool
    var hideBrowserTabIcons: Bool
    var hideBrowserAddressBar: Bool
    var appFilterMode: AppFilterMode
    var excludedApps: [String]
    var includedApps: [String]

    init(
        id: UUID = UUID(),
        name: String,
        userTerms: [String],
        customRegexes: [CustomRegexRule] = [],
        enabledCategories: Set<SensitiveCategory>,
        ocrFallbackEnabled: Bool = true,
        blurStyle: BlurStyle = .blur,
        blurIntensity: Double = 22,
        hoverRevealEnabled: Bool = true,
        hideBrowserTabNames: Bool = false,
        hideBrowserTabIcons: Bool = false,
        hideBrowserAddressBar: Bool = false,
        appFilterMode: AppFilterMode = .allExceptExcluded,
        excludedApps: [String] = [],
        includedApps: [String] = []
    ) {
        self.id = id
        self.name = name
        self.userTerms = userTerms
        self.customRegexes = customRegexes
        self.enabledCategories = enabledCategories
        self.ocrFallbackEnabled = ocrFallbackEnabled
        self.blurStyle = blurStyle
        self.blurIntensity = blurIntensity
        self.hoverRevealEnabled = hoverRevealEnabled
        self.hideBrowserTabNames = hideBrowserTabNames
        self.hideBrowserTabIcons = hideBrowserTabIcons
        self.hideBrowserAddressBar = hideBrowserAddressBar
        self.appFilterMode = appFilterMode
        self.excludedApps = excludedApps
        self.includedApps = includedApps
    }

    enum CodingKeys: String, CodingKey {
        case id, name, userTerms, customRegexes, enabledCategories, ocrFallbackEnabled, blurStyle, blurIntensity, hoverRevealEnabled
        case hideBrowserTabNames, hideBrowserTabIcons, hideBrowserAddressBar
        case appFilterMode, excludedApps, includedApps
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        userTerms = try c.decodeIfPresent([String].self, forKey: .userTerms) ?? []
        customRegexes = try c.decodeIfPresent([CustomRegexRule].self, forKey: .customRegexes) ?? []
        enabledCategories = try c.decodeIfPresent(Set<SensitiveCategory>.self, forKey: .enabledCategories) ?? []
        ocrFallbackEnabled = try c.decodeIfPresent(Bool.self, forKey: .ocrFallbackEnabled) ?? true
        blurStyle = try c.decodeIfPresent(BlurStyle.self, forKey: .blurStyle) ?? .blur
        blurIntensity = try c.decodeIfPresent(Double.self, forKey: .blurIntensity) ?? 22
        hoverRevealEnabled = try c.decodeIfPresent(Bool.self, forKey: .hoverRevealEnabled) ?? true
        hideBrowserTabNames = try c.decodeIfPresent(Bool.self, forKey: .hideBrowserTabNames) ?? false
        hideBrowserTabIcons = try c.decodeIfPresent(Bool.self, forKey: .hideBrowserTabIcons) ?? false
        hideBrowserAddressBar = try c.decodeIfPresent(Bool.self, forKey: .hideBrowserAddressBar) ?? false
        appFilterMode = try c.decodeIfPresent(AppFilterMode.self, forKey: .appFilterMode) ?? .allExceptExcluded
        excludedApps = try c.decodeIfPresent([String].self, forKey: .excludedApps) ?? []
        includedApps = try c.decodeIfPresent([String].self, forKey: .includedApps) ?? []
    }

    var appFilterConfig: AppFilterConfig {
        AppFilterConfig(mode: appFilterMode, excludedApps: excludedApps, includedApps: includedApps)
    }
}

/// Persists user configuration and saved profiles in UserDefaults, keeping active settings
/// and the selected `PrivacyProfile` automatically synchronized.
@MainActor
final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults = UserDefaults.standard
    private var isApplyingProfile = false
    /// Monotonic counter incremented on every change so the Chrome extension knows immediately when state updated.
    private(set) var revision: Int = 1

    private func notifyChanged() {
        revision &+= 1
        if !isApplyingProfile {
            syncCurrentStateIntoActiveProfile()
        }
        NotificationCenter.default.post(name: .settingsDidChange, object: self)
    }

    private enum Key {
        static let profiles = "savedPrivacyProfiles_v1"
        static let activeProfileID = "activePrivacyProfileID_v1"
        static let userTerms = "userTerms"
        static let customRegexes = "customRegexes_v1"
        static let enabledCategories = "enabledCategories"
        static let blurStyle = "blurStyle"
        static let blurIntensity = "blurIntensity"
        static let ocrFallbackEnabled = "ocrFallbackEnabled"
        static let includeInScreenShare = "includeInScreenShare"
        static let matchInsideWords = "matchInsideWords"
        static let scrollPredictionEnabled = "scrollPredictionEnabled"
        static let hoverRevealEnabled = "hoverRevealEnabled"
        static let hoverRevealDelay = "hoverRevealDelay"
        static let hideBrowserTabNames = "hideBrowserTabNames"
        static let hideBrowserTabIcons = "hideBrowserTabIcons"
        static let hideBrowserAddressBar = "hideBrowserAddressBar"
        static let appFilterMode = "appFilterMode"
        static let excludedApps = "excludedApps"
        static let includedApps = "includedApps"
        static let checkForUpdatesAutomatically = "checkForUpdatesAutomatically"
    }

    private init() {
        bootstrapProfilesIfNeeded()
    }

    // MARK: - Saved Profiles

    private(set) var profiles: [PrivacyProfile] = []
    private(set) var activeProfileID: UUID = UUID()

    var activeProfile: PrivacyProfile? {
        profiles.first { $0.id == activeProfileID }
    }

    private func bootstrapProfilesIfNeeded() {
        if let data = defaults.data(forKey: Key.profiles),
           let decoded = try? JSONDecoder().decode([PrivacyProfile].self, from: data),
           !decoded.isEmpty {
            self.profiles = decoded
            if let savedIDStr = defaults.string(forKey: Key.activeProfileID),
               let savedID = UUID(uuidString: savedIDStr),
               decoded.contains(where: { $0.id == savedID }) {
                self.activeProfileID = savedID
            } else {
                self.activeProfileID = decoded[0].id
            }
            applyProfileToActiveSettings(activeProfile ?? decoded[0], notify: false)
            return
        }

        // First run with Saved Profiles: seed from user's existing words & settings so nothing is lost,
        // plus one editable "Presentation" starter profile.
        let currentTerms = userTerms
        let defaultProfile = PrivacyProfile(
            name: "Default",
            userTerms: currentTerms,
            enabledCategories: enabledCategories.union(currentTerms.isEmpty ? [] : [.userTerm]),
            ocrFallbackEnabled: ocrFallbackEnabled,
            blurStyle: blurStyle,
            blurIntensity: blurIntensity,
            hoverRevealEnabled: hoverRevealEnabled,
            hideBrowserTabNames: hideBrowserTabNames,
            hideBrowserTabIcons: hideBrowserTabIcons,
            hideBrowserAddressBar: hideBrowserAddressBar,
            appFilterMode: appFilterMode,
            excludedApps: excludedApps,
            includedApps: includedApps
        )
        let presentationProfile = PrivacyProfile(
            name: "Presentation",
            userTerms: currentTerms,
            enabledCategories: [.userTerm, .email, .phone, .secret, .creditCard, .iban, .currency, .qrCode, .ipAddress],
            ocrFallbackEnabled: true,
            blurStyle: blurStyle,
            blurIntensity: max(24, blurIntensity),
            hoverRevealEnabled: true,
            hideBrowserTabNames: true,
            hideBrowserTabIcons: true,
            hideBrowserAddressBar: true,
            appFilterMode: .allExceptExcluded
        )
        let browserOnlyProfile = PrivacyProfile(
            name: "Browser Only",
            userTerms: currentTerms,
            enabledCategories: enabledCategories.union(currentTerms.isEmpty ? [] : [.userTerm]),
            ocrFallbackEnabled: ocrFallbackEnabled,
            blurStyle: blurStyle,
            blurIntensity: blurIntensity,
            hoverRevealEnabled: hoverRevealEnabled,
            hideBrowserTabNames: true,
            hideBrowserTabIcons: true,
            hideBrowserAddressBar: true,
            appFilterMode: .browsersOnly
        )

        self.profiles = [defaultProfile, presentationProfile, browserOnlyProfile]
        self.activeProfileID = defaultProfile.id
        persistProfiles()
    }

    private func persistProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            defaults.set(data, forKey: Key.profiles)
        }
        defaults.set(activeProfileID.uuidString, forKey: Key.activeProfileID)
    }

    private func syncCurrentStateIntoActiveProfile() {
        guard let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        profiles[idx].userTerms = userTerms
        profiles[idx].customRegexes = customRegexes
        profiles[idx].enabledCategories = enabledCategories
        profiles[idx].ocrFallbackEnabled = ocrFallbackEnabled
        profiles[idx].blurStyle = blurStyle
        profiles[idx].blurIntensity = blurIntensity
        profiles[idx].hoverRevealEnabled = hoverRevealEnabled
        profiles[idx].hideBrowserTabNames = hideBrowserTabNames
        profiles[idx].hideBrowserTabIcons = hideBrowserTabIcons
        profiles[idx].hideBrowserAddressBar = hideBrowserAddressBar
        profiles[idx].appFilterMode = appFilterMode
        profiles[idx].excludedApps = excludedApps
        profiles[idx].includedApps = includedApps
        persistProfiles()
    }

    private func applyProfileToActiveSettings(_ profile: PrivacyProfile, notify: Bool) {
        isApplyingProfile = true
        defaults.set(profile.userTerms, forKey: Key.userTerms)
        cachedCustomRegexes = profile.customRegexes
        if let rxData = try? JSONEncoder().encode(profile.customRegexes) {
            defaults.set(rxData, forKey: Key.customRegexes)
        }
        defaults.set(profile.enabledCategories.map(\.rawValue), forKey: Key.enabledCategories)
        defaults.set(profile.ocrFallbackEnabled, forKey: Key.ocrFallbackEnabled)
        defaults.set(profile.blurStyle.rawValue, forKey: Key.blurStyle)
        defaults.set(profile.blurIntensity, forKey: Key.blurIntensity)
        defaults.set(profile.hoverRevealEnabled, forKey: Key.hoverRevealEnabled)
        defaults.set(profile.hideBrowserTabNames, forKey: Key.hideBrowserTabNames)
        defaults.set(profile.hideBrowserTabIcons, forKey: Key.hideBrowserTabIcons)
        defaults.set(profile.hideBrowserAddressBar, forKey: Key.hideBrowserAddressBar)
        defaults.set(profile.appFilterMode.rawValue, forKey: Key.appFilterMode)
        defaults.set(profile.excludedApps, forKey: Key.excludedApps)
        defaults.set(profile.includedApps, forKey: Key.includedApps)
        isApplyingProfile = false

        if notify {
            revision &+= 1
            NotificationCenter.default.post(name: .settingsDidChange, object: self)
        }
    }

    func selectProfile(id: UUID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        activeProfileID = profile.id
        persistProfiles()
        applyProfileToActiveSettings(profile, notify: true)
    }

    @discardableResult
    func createProfile(name: String, copyCurrent: Bool = true) -> PrivacyProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? "Profile \(profiles.count + 1)" : trimmed

        let profile: PrivacyProfile
        if copyCurrent {
            profile = PrivacyProfile(
                name: finalName,
                userTerms: userTerms,
                customRegexes: customRegexes,
                enabledCategories: enabledCategories,
                ocrFallbackEnabled: ocrFallbackEnabled,
                blurStyle: blurStyle,
                blurIntensity: blurIntensity,
                hoverRevealEnabled: hoverRevealEnabled,
                hideBrowserTabNames: hideBrowserTabNames,
                hideBrowserTabIcons: hideBrowserTabIcons,
                hideBrowserAddressBar: hideBrowserAddressBar,
                appFilterMode: appFilterMode,
                excludedApps: excludedApps,
                includedApps: includedApps
            )
        } else {
            profile = PrivacyProfile(
                name: finalName,
                userTerms: [],
                enabledCategories: Self.defaultEnabled
            )
        }
        profiles.append(profile)
        activeProfileID = profile.id
        persistProfiles()
        applyProfileToActiveSettings(profile, notify: true)
        return profile
    }

    func renameProfile(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[idx].name = trimmed
        persistProfiles()
        revision &+= 1
        NotificationCenter.default.post(name: .settingsDidChange, object: self)
    }

    @discardableResult
    func duplicateProfile(id: UUID) -> PrivacyProfile? {
        guard let source = profiles.first(where: { $0.id == id }) else { return nil }
        var copy = source
        copy.id = UUID()
        copy.name = "\(source.name) Copy"
        profiles.append(copy)
        activeProfileID = copy.id
        persistProfiles()
        applyProfileToActiveSettings(copy, notify: true)
        return copy
    }

    func deleteProfile(id: UUID) {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == id }
        if !profiles.contains(where: { $0.id == activeProfileID }), let first = profiles.first {
            activeProfileID = first.id
            persistProfiles()
            applyProfileToActiveSettings(first, notify: true)
        } else {
            persistProfiles()
            revision &+= 1
            NotificationCenter.default.post(name: .settingsDidChange, object: self)
        }
    }

    // MARK: - User terms

    var userTerms: [String] {
        get {
            if let saved = defaults.stringArray(forKey: Key.userTerms) {
                return saved
            }
            let fullName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
            return fullName.isEmpty ? [] : [fullName]
        }
        set { defaults.set(newValue, forKey: Key.userTerms); notifyChanged() }
    }

    // In-memory cache of custom regexes (avoids JSONDecoder allocation on every frame/scan!)
    private var cachedCustomRegexes: [CustomRegexRule]?

    // MARK: - Custom Regex Rules

    var customRegexes: [CustomRegexRule] {
        get {
            if let cached = cachedCustomRegexes { return cached }
            guard let data = defaults.data(forKey: Key.customRegexes),
                  let rules = try? JSONDecoder().decode([CustomRegexRule].self, from: data) else {
                cachedCustomRegexes = []
                return []
            }
            cachedCustomRegexes = rules
            return rules
        }
        set {
            cachedCustomRegexes = newValue
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Key.customRegexes)
            }
            notifyChanged()
        }
    }

    var effectiveEnabledCategories: Set<SensitiveCategory> {
        var result = enabledCategories
        let hasActiveCustom = customRegexes.contains {
            $0.isEnabled && !$0.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if hasActiveCustom { result.insert(.customRegex) }
        if hideBrowserAddressBar { result.insert(.browserAddressBar) }
        return result
    }

    // MARK: - Enabled categories

    private static let defaultEnabled: Set<SensitiveCategory> = [
        .email, .phone, .creditCard, .iban, .ssn, .secret, .userTerm
    ]

    var enabledCategories: Set<SensitiveCategory> {
        get {
            guard let raw = defaults.array(forKey: Key.enabledCategories) as? [String] else {
                return Self.defaultEnabled
            }
            return Set(raw.compactMap { SensitiveCategory(rawValue: $0) })
        }
        set {
            defaults.set(newValue.map(\.rawValue), forKey: Key.enabledCategories)
            notifyChanged()
        }
    }

    // MARK: - Blur appearance

    var blurStyle: BlurStyle {
        get {
            guard let raw = defaults.string(forKey: Key.blurStyle),
                  let style = BlurStyle(rawValue: raw) else { return .blur }
            return style
        }
        set { defaults.set(newValue.rawValue, forKey: Key.blurStyle); notifyChanged() }
    }

    var blurIntensity: Double {
        get {
            let v = defaults.double(forKey: Key.blurIntensity)
            return v == 0 ? 22 : v
        }
        set { defaults.set(newValue, forKey: Key.blurIntensity); notifyChanged() }
    }

    // MARK: - Hover-to-Reveal (Peek)

    var hoverRevealEnabled: Bool {
        get {
            if defaults.object(forKey: Key.hoverRevealEnabled) == nil { return true }
            return defaults.bool(forKey: Key.hoverRevealEnabled)
        }
        set { defaults.set(newValue, forKey: Key.hoverRevealEnabled); notifyChanged() }
    }

    var hoverRevealDelay: Double {
        get {
            let v = defaults.double(forKey: Key.hoverRevealDelay)
            return v == 0 ? 0.45 : v
        }
        set { defaults.set(newValue, forKey: Key.hoverRevealDelay); notifyChanged() }
    }

    // MARK: - Visual & Tracking Options

    var ocrFallbackEnabled: Bool {
        get {
            if defaults.object(forKey: Key.ocrFallbackEnabled) == nil { return true }
            return defaults.bool(forKey: Key.ocrFallbackEnabled)
        }
        set { defaults.set(newValue, forKey: Key.ocrFallbackEnabled); notifyChanged() }
    }

    var includeInScreenShare: Bool {
        get {
            if defaults.object(forKey: Key.includeInScreenShare) == nil { return true }
            return defaults.bool(forKey: Key.includeInScreenShare)
        }
        set { defaults.set(newValue, forKey: Key.includeInScreenShare); notifyChanged() }
    }

    var matchInsideWords: Bool {
        get {
            if defaults.object(forKey: Key.matchInsideWords) == nil { return true }
            return defaults.bool(forKey: Key.matchInsideWords)
        }
        set { defaults.set(newValue, forKey: Key.matchInsideWords); notifyChanged() }
    }

    var scrollPredictionEnabled: Bool {
        get {
            if defaults.object(forKey: Key.scrollPredictionEnabled) == nil { return true }
            return defaults.bool(forKey: Key.scrollPredictionEnabled)
        }
        set { defaults.set(newValue, forKey: Key.scrollPredictionEnabled); notifyChanged() }
    }

    // MARK: - Browser Chrome Privacy (Tabs & URL Address Bar)

    var hideBrowserTabNames: Bool {
        get { defaults.bool(forKey: Key.hideBrowserTabNames) }
        set { defaults.set(newValue, forKey: Key.hideBrowserTabNames); notifyChanged() }
    }

    var hideBrowserTabIcons: Bool {
        get { defaults.bool(forKey: Key.hideBrowserTabIcons) }
        set { defaults.set(newValue, forKey: Key.hideBrowserTabIcons); notifyChanged() }
    }

    var hideBrowserAddressBar: Bool {
        get { defaults.bool(forKey: Key.hideBrowserAddressBar) }
        set { defaults.set(newValue, forKey: Key.hideBrowserAddressBar); notifyChanged() }
    }

    // MARK: - App Scope Filtering (All / Browsers Only / Include / Exclude)

    var appFilterMode: AppFilterMode {
        get {
            guard let raw = defaults.string(forKey: Key.appFilterMode),
                  let mode = AppFilterMode(rawValue: raw) else { return .allExceptExcluded }
            return mode
        }
        set { defaults.set(newValue.rawValue, forKey: Key.appFilterMode); notifyChanged() }
    }

    var excludedApps: [String] {
        get { defaults.stringArray(forKey: Key.excludedApps) ?? [] }
        set { defaults.set(newValue, forKey: Key.excludedApps); notifyChanged() }
    }

    var includedApps: [String] {
        get { defaults.stringArray(forKey: Key.includedApps) ?? [] }
        set { defaults.set(newValue, forKey: Key.includedApps); notifyChanged() }
    }

    var appFilterConfig: AppFilterConfig {
        AppFilterConfig(mode: appFilterMode, excludedApps: excludedApps, includedApps: includedApps)
    }

    // MARK: - Software Updates

    var checkForUpdatesAutomatically: Bool {
        get {
            if defaults.object(forKey: Key.checkForUpdatesAutomatically) == nil { return true }
            return defaults.bool(forKey: Key.checkForUpdatesAutomatically)
        }
        set { defaults.set(newValue, forKey: Key.checkForUpdatesAutomatically); notifyChanged() }
    }
}
