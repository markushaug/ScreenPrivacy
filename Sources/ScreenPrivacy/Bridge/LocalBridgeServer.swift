import Foundation
import Network

extension Notification.Name {
    static let browserBridgeStatusChanged = Notification.Name("ScreenPrivacy.browserBridgeStatusChanged")
}

/// Lightweight localhost-only (`127.0.0.1:49381`) HTTP JSON bridge connecting `ScreenPrivacy.app`
/// with the clean-room `ScreenPrivacy Companion` Chrome/Brave/Arc extension.
///
/// Security:
/// - Bound strictly to loopback `127.0.0.1` (never reachable from LAN/internet).
/// - Syncs active state, saved profiles, words to hide, categories, and blur appearance two-way.
/// - Tracks browser heartbeats so `LiveTracker` knows when the browser extension is actively
///   redacting web pages in-DOM (preventing duplicate floating macOS overlay boxes while scrolling Chrome!).
@MainActor
final class LocalBridgeServer {
    static let shared = LocalBridgeServer()

    let port: UInt16 = 49381
    private var listener: NWListener?
    private let networkQueue = DispatchQueue(label: "com.markus.screenprivacy.bridge", qos: .userInitiated)

    /// Map of connected browser owner names -> (timestamp, activeTabProtected).
    private var browserHeartbeats: [String: (ts: CFTimeInterval, tabProtected: Bool)] = [:]
    private var pruneTimer: Timer?

    /// Provided by `AppDelegate` so the bridge can read/toggle live protection state.
    var isProtectionActiveProvider: (() -> Bool)?
    var onToggleProtection: (() -> Void)?

    private let heartbeatTTL: CFTimeInterval = 6.0

    /// Browsers that have the extension installed & communicating.
    var connectedBrowsers: Set<String> {
        let now = CFAbsoluteTimeGetCurrent()
        return Set(browserHeartbeats.compactMap { (name, entry) in
            (now - entry.ts) <= heartbeatTTL ? name : nil
        })
    }

    /// Browsers whose CURRENTLY FOCUSED tab is confirmed actively protected by `content.js` DOM redaction!
    /// (False when viewing a Chrome PDF, `chrome://` page, or Web Store tab — so macOS OCR seamlessly covers those!)
    var domProtectedBrowsers: Set<String> {
        let now = CFAbsoluteTimeGetCurrent()
        return Set(browserHeartbeats.compactMap { (name, entry) in
            ((now - entry.ts) <= heartbeatTTL && entry.tabProtected) ? name : nil
        })
    }

    var isExtensionConnected: Bool {
        !connectedBrowsers.isEmpty
    }

    private init() {}

    func start() {
        guard listener == nil else { return }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)

            let nwListener = try NWListener(using: params)
            nwListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            nwListener.start(queue: networkQueue)
            self.listener = nwListener
        } catch {
            // Port busy or unavailable; silently degrade.
        }

        pruneTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pruneExpiredHeartbeats()
            }
        }
    }

    func stop() {
        pruneTimer?.invalidate()
        pruneTimer = nil
        listener?.cancel()
        listener = nil
        browserHeartbeats.removeAll()
    }

    private func recordHeartbeat(browserName: String, tabProtected: Bool) {
        let wasConnected = isExtensionConnected
        let prevDOMSet = domProtectedBrowsers
        browserHeartbeats[browserName] = (CFAbsoluteTimeGetCurrent(), tabProtected)
        if wasConnected != isExtensionConnected || prevDOMSet != domProtectedBrowsers {
            NotificationCenter.default.post(name: .browserBridgeStatusChanged, object: nil)
        }
    }

    private func pruneExpiredHeartbeats() {
        let now = CFAbsoluteTimeGetCurrent()
        let before = browserHeartbeats.count
        browserHeartbeats = browserHeartbeats.filter { (now - $0.value.ts) <= heartbeatTTL }
        if browserHeartbeats.count != before {
            NotificationCenter.default.post(name: .browserBridgeStatusChanged, object: nil)
        }
    }

    // MARK: - Minimal HTTP/1.1 Loopback Handler

    nonisolated private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: networkQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty,
                  let rawRequest = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let parsed = Self.parseHTTPRequest(rawRequest)
            if parsed.method == "OPTIONS" {
                Self.sendResponse(status: "204 No Content", body: Data(), on: connection)
                return
            }

            Task { @MainActor in
                let responseData = self.routeRequest(method: parsed.method, path: parsed.path, body: parsed.body)
                Self.sendResponse(status: "200 OK", body: responseData, on: connection)
            }
        }
    }

    private func routeRequest(method: String, path: String, body: String) -> Data {
        let store = SettingsStore.shared
        let jsonBody = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:]

        let tabProtected = (jsonBody["activeTabProtected"] as? Bool) ?? false
        var browserNames: [String] = []
        if let browserHint = jsonBody["browser"] as? String, !browserHint.isEmpty {
            browserNames = Self.macOSAppNames(forBrowserHint: browserHint)
            for mapped in browserNames {
                recordHeartbeat(browserName: mapped, tabProtected: tabProtected)
            }
        }

        switch (method, path) {
        case ("GET", "/api/state"), ("POST", "/api/heartbeat"):
            if method == "POST" && jsonBody["browser"] == nil {
                browserNames = ["Google Chrome"]
                recordHeartbeat(browserName: "Google Chrome", tabProtected: tabProtected)
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/toggle"):
            onToggleProtection?()
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/select-profile"):
            if let idStr = jsonBody["profileId"] as? String, let uuid = UUID(uuidString: idStr) {
                store.selectProfile(id: uuid)
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/terms/add"):
            if let raw = jsonBody["term"] as? String {
                let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !term.isEmpty {
                    var terms = store.userTerms
                    if !terms.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) {
                        terms.append(term)
                        if !store.enabledCategories.contains(.userTerm) {
                            var cats = store.enabledCategories
                            cats.insert(.userTerm)
                            store.enabledCategories = cats
                        }
                        store.userTerms = terms
                    }
                }
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/terms/remove"):
            if let raw = jsonBody["term"] as? String {
                var terms = store.userTerms
                terms.removeAll { $0.caseInsensitiveCompare(raw) == .orderedSame }
                store.userTerms = terms
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/style"):
            if let rawStyle = jsonBody["blurStyle"] as? String, let s = BlurStyle(rawValue: rawStyle) {
                store.blurStyle = s
            }
            if let intensity = jsonBody["blurIntensity"] as? Double {
                store.blurIntensity = max(4, min(50, intensity))
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/browser-privacy"):
            if let v = jsonBody["hideBrowserTabNames"] as? Bool {
                store.hideBrowserTabNames = v
            }
            if let v = jsonBody["hideBrowserTabIcons"] as? Bool {
                store.hideBrowserTabIcons = v
            }
            if let v = jsonBody["hideBrowserAddressBar"] as? Bool {
                store.hideBrowserAddressBar = v
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        case ("POST", "/api/app-filter"):
            if let rawMode = jsonBody["appFilterMode"] as? String,
               let mode = AppFilterMode(rawValue: rawMode) {
                store.appFilterMode = mode
            }
            return encodeStatePayload(forBrowserNames: browserNames)

        default:
            return encodeStatePayload(forBrowserNames: browserNames)
        }
    }

    private func encodeStatePayload(forBrowserNames browserNames: [String] = []) -> Data {
        let store = SettingsStore.shared
        let appFilter = store.appFilterConfig
        let globalActive = isProtectionActiveProvider?() ?? true
        let browserAllowed = browserNames.isEmpty ? true : browserNames.contains { appFilter.shouldProtect(appName: $0) }
        let profilesArray: [[String: Any]] = store.profiles.map { p in
            [
                "id": p.id.uuidString,
                "name": p.name,
                "termCount": p.userTerms.count
            ]
        }
        let customRegexPayload: [[String: Any]] = store.customRegexes.map { r in
            [
                "id": r.id.uuidString,
                "name": r.name,
                "pattern": r.pattern,
                "isCaseInsensitive": r.isCaseInsensitive,
                "isEnabled": r.isEnabled
            ]
        }
        let payload: [String: Any] = [
            "ok": true,
            "revision": store.revision,
            "isActive": globalActive && browserAllowed,
            "globalActive": globalActive,
            "browserAllowed": browserAllowed,
            "activeProfileId": store.activeProfileID.uuidString,
            "activeProfileName": store.activeProfile?.name ?? "Default",
            "profiles": profilesArray,
            "current": [
                "userTerms": store.userTerms,
                "customRegexes": customRegexPayload,
                "enabledCategories": Array(store.effectiveEnabledCategories.map(\.rawValue)),
                "blurStyle": store.blurStyle.rawValue,
                "blurIntensity": store.blurIntensity,
                "hoverRevealEnabled": store.hoverRevealEnabled,
                "hoverRevealDelay": store.hoverRevealDelay,
                "matchInsideWords": store.matchInsideWords,
                "hideBrowserTabNames": store.hideBrowserTabNames,
                "hideBrowserTabIcons": store.hideBrowserTabIcons,
                "hideBrowserAddressBar": store.hideBrowserAddressBar,
                "appFilterMode": store.appFilterMode.rawValue,
                "appFilterSummary": appFilter.summaryLabel
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
    }

    private static func macOSAppNames(forBrowserHint hint: String) -> [String] {
        let h = hint.lowercased()
        if h.contains("edg/") || h.contains("edge") { return ["Microsoft Edge"] }
        if h.contains("vivaldi") { return ["Vivaldi"] }
        if h.contains("opr/") || h.contains("opera") { return ["Opera"] }
        if h.contains("brave") { return ["Brave Browser"] }
        if h.contains("arc") { return ["Arc"] }
        return ["Google Chrome"]
    }

    nonisolated private static func parseHTTPRequest(_ raw: String) -> (method: String, path: String, body: String) {
        let parts = raw.components(separatedBy: "\r\n\r\n")
        let headerBlock = parts.first ?? ""
        let body = parts.dropFirst().joined(separator: "\r\n\r\n")
        let firstLine = headerBlock.components(separatedBy: "\r\n").first ?? ""
        let tokens = firstLine.split(separator: " ")
        let method = tokens.first.map(String.init) ?? "GET"
        let fullPath = tokens.dropFirst().first.map(String.init) ?? "/"
        let cleanPath = fullPath.split(separator: "?").first.map(String.init) ?? "/"
        return (method, cleanPath, body)
    }

    nonisolated private static func sendResponse(status: String, body: Data, on connection: NWConnection) {
        let headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var packet = Data(headers.utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
