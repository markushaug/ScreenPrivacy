import Foundation
import Network
import Security
import os

extension Notification.Name {
    static let browserBridgeStatusChanged = Notification.Name("ScreenPrivacy.browserBridgeStatusChanged")
}

/// Parsed HTTP/1.1 request received by the loopback bridge.
struct ParsedBridgeHTTPRequest: Sendable, Equatable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: String
}

/// Result of validating an incoming bridge HTTP request before routing.
enum BridgeAuthResult: Sendable, Equatable {
    case allowed(origin: String)
    case rejected(status: String, errorCode: String)
}

/// Hardened localhost-only (`127.0.0.1:49381`) HTTP JSON bridge connecting `ScreenPrivacy.app`
/// with the `ScreenPrivacy` Chrome/Brave/Arc/Edge companion extension.
///
/// Defense-in-depth security model:
/// 1. Bound strictly to loopback `127.0.0.1` (unreachable from LAN/internet).
/// 2. Zero CORS headers (`Access-Control-Allow-*` omitted; `OPTIONS` and `GET` rejected with `405`).
/// 3. Strict `Host: 127.0.0.1:49381` validation (blocks DNS rebinding).
/// 4. Strict `Origin` validation allowing only browser extension origins (`chrome-extension://[a-p]{32}` / `moz-extension://...`)
///    and rejecting all websites (`http://`, `https://`, `file://`, `null`, or missing `Origin`).
/// 5. Strict `Content-Type: application/json` enforcement (blocks HTML form CSRF).
/// 6. Mandatory 256-bit cryptographic pairing token in `X-ScreenPrivacy-Token` (constant-time comparison,
///    stored with `0600` permissions in Application Support, never passed to webpage content scripts).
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
    nonisolated private static let maxRequestBytes = 65_536
    nonisolated private static let maxConcurrentConnections = 16
    nonisolated private static let readTimeoutSeconds: TimeInterval = 3.0
    private static let maxTermLength = 200
    private static let maxUserTermsCount = 500
    nonisolated private let activeConnectionCount = OSAllocatedUnfairLock(initialState: 0)

    /// 256-bit random pairing token persisted with `0600` permissions.
    private(set) var pairingToken: String

    /// Browsers that have the paired extension actively communicating.
    var connectedBrowsers: Set<String> {
        let now = CFAbsoluteTimeGetCurrent()
        return Set(browserHeartbeats.compactMap { (name, entry) in
            (now - entry.ts) <= heartbeatTTL ? name : nil
        })
    }

    /// Browsers whose CURRENTLY FOCUSED tab is confirmed actively protected by `content.js` DOM redaction.
    var domProtectedBrowsers: Set<String> {
        let now = CFAbsoluteTimeGetCurrent()
        return Set(browserHeartbeats.compactMap { (name, entry) in
            ((now - entry.ts) <= heartbeatTTL && entry.tabProtected) ? name : nil
        })
    }

    var isExtensionConnected: Bool {
        !connectedBrowsers.isEmpty
    }

    private init() {
        self.pairingToken = Self.loadOrCreatePairingToken()
    }

    /// Generates a brand-new 256-bit pairing token, immediately disconnecting any previously paired clients.
    @discardableResult
    func regeneratePairingToken() -> String {
        let next = Self.generateRandomHexToken(byteCount: 32)
        Self.persistPairingToken(next)
        pairingToken = next
        browserHeartbeats.removeAll()
        NotificationCenter.default.post(name: .browserBridgeStatusChanged, object: nil)
        return next
    }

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

    // MARK: - Secure Pairing Token Persistence (`0600`)

    private static var tokenFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent("ScreenPrivacy", isDirectory: true)
            .appendingPathComponent("bridge-token")
    }

    private static func loadOrCreatePairingToken() -> String {
        let url = tokenFileURL
        if let raw = try? String(contentsOf: url, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.count == 64 && trimmed.allSatisfy(\.isHexDigit) {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                return trimmed
            }
        }
        let fresh = generateRandomHexToken(byteCount: 32)
        persistPairingToken(fresh)
        return fresh
    }

    private static func persistPairingToken(_ token: String) {
        let url = tokenFileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = Data((token + "\n").utf8)
        let tmp = dir.appendingPathComponent(".bridge-token.tmp.\(UUID().uuidString)")
        FileManager.default.createFile(
            atPath: tmp.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    nonisolated static func generateRandomHexToken(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for i in 0..<byteCount {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - HTTP/1.1 Loopback Receiver (with Buffering & Size Limits)

    nonisolated private func handleConnection(_ connection: NWConnection) {
        let accepted = activeConnectionCount.withLock { count -> Bool in
            guard count < Self.maxConcurrentConnections else { return false }
            count += 1
            return true
        }
        guard accepted else {
            connection.cancel()
            return
        }

        let released = OSAllocatedUnfairLock(initialState: false)
        let releaseSlot: @Sendable () -> Void = { [weak self] in
            let shouldDecrement = released.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            if shouldDecrement {
                self?.activeConnectionCount.withLock { $0 = max(0, $0 - 1) }
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + Self.readTimeoutSeconds)
        timer.setEventHandler { [weak connection] in
            connection?.cancel()
            releaseSlot()
        }
        timer.resume()

        let cancelDeadline: @Sendable () -> Void = {
            timer.cancel()
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                cancelDeadline()
                releaseSlot()
            default:
                break
            }
        }
        connection.start(queue: networkQueue)
        receiveBuffered(on: connection, buffer: Data(), cancelDeadline: cancelDeadline, releaseSlot: releaseSlot)
    }

    nonisolated private func receiveBuffered(
        on connection: NWConnection,
        buffer: Data,
        cancelDeadline: @escaping @Sendable () -> Void,
        releaseSlot: @escaping @Sendable () -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes) { [weak self] data, _, isComplete, error in
            guard let self else {
                cancelDeadline()
                connection.cancel()
                releaseSlot()
                return
            }
            if error != nil {
                cancelDeadline()
                connection.cancel()
                releaseSlot()
                return
            }

            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }
            if accumulated.count > Self.maxRequestBytes {
                cancelDeadline()
                Self.sendJSONError(status: "413 Payload Too Large", code: "payload_too_large", on: connection, completion: releaseSlot)
                return
            }
            if accumulated.isEmpty && isComplete {
                cancelDeadline()
                connection.cancel()
                releaseSlot()
                return
            }

            let headerDelimiter = Data("\r\n\r\n".utf8)
            guard let headerEndRange = accumulated.range(of: headerDelimiter) else {
                if isComplete {
                    cancelDeadline()
                    Self.sendJSONError(status: "400 Bad Request", code: "malformed_request", on: connection, completion: releaseSlot)
                } else {
                    self.receiveBuffered(on: connection, buffer: accumulated, cancelDeadline: cancelDeadline, releaseSlot: releaseSlot)
                }
                return
            }

            let headerData = accumulated[..<headerEndRange.lowerBound]
            guard let headerText = String(data: headerData, encoding: .utf8) else {
                cancelDeadline()
                Self.sendJSONError(status: "400 Bad Request", code: "invalid_headers", on: connection, completion: releaseSlot)
                return
            }

            let bodyStart = headerEndRange.upperBound
            let parsedHeaders = Self.parseHeaderBlock(headerText)
            let expectedLength = parsedHeaders.headers["content-length"].flatMap { Int($0) } ?? 0
            if expectedLength < 0 || expectedLength > Self.maxRequestBytes {
                cancelDeadline()
                Self.sendJSONError(status: "413 Payload Too Large", code: "payload_too_large", on: connection, completion: releaseSlot)
                return
            }

            let availableBodyBytes = accumulated.count - bodyStart
            if availableBodyBytes < expectedLength && !isComplete {
                self.receiveBuffered(on: connection, buffer: accumulated, cancelDeadline: cancelDeadline, releaseSlot: releaseSlot)
                return
            }

            cancelDeadline()
            let bodyEnd = min(accumulated.count, bodyStart + expectedLength)
            let bodyData = accumulated[bodyStart..<bodyEnd]
            let bodyString = String(data: bodyData, encoding: .utf8) ?? ""
            let parsed = ParsedBridgeHTTPRequest(
                method: parsedHeaders.method,
                path: parsedHeaders.path,
                headers: parsedHeaders.headers,
                body: bodyString
            )

            Task { @MainActor in
                let auth = Self.validateRequest(parsed, expectedToken: self.pairingToken, port: self.port)
                switch auth {
                case .rejected(let status, let code):
                    Self.sendJSONError(status: status, code: code, on: connection, completion: releaseSlot)
                case .allowed:
                    let (status, responseData) = self.routeRequest(method: parsed.method, path: parsed.path, body: parsed.body)
                    Self.sendResponse(status: status, body: responseData, on: connection, completion: releaseSlot)
                }
            }
        }
    }

    // MARK: - Request Security Validation (Pure & Unit-Tested)

    nonisolated static func validateRequest(
        _ parsed: ParsedBridgeHTTPRequest,
        expectedToken: String,
        port: UInt16 = 49381
    ) -> BridgeAuthResult {
        // 1. Only POST is accepted — rejects OPTIONS preflights and GET reads outright.
        guard parsed.method == "POST" else {
            return .rejected(status: "405 Method Not Allowed", errorCode: "method_not_allowed")
        }

        // 2. Strict Host validation prevents DNS rebinding attacks.
        let host = (parsed.headers["host"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard host == "127.0.0.1:\(port)" else {
            return .rejected(status: "403 Forbidden", errorCode: "invalid_host")
        }

        // 3. Strict Origin & Sec-Fetch-Site validation — reject websites (http/https/file/null) and missing Origin.
        let origin = (parsed.headers["origin"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAllowedExtensionOrigin(origin) else {
            return .rejected(status: "403 Forbidden", errorCode: "invalid_origin")
        }
        if let fetchSite = parsed.headers["sec-fetch-site"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !fetchSite.isEmpty, fetchSite != "none" {
            return .rejected(status: "403 Forbidden", errorCode: "invalid_fetch_site")
        }

        // 4. Require application/json Content-Type (blocks simple HTML form CSRF).
        let contentType = (parsed.headers["content-type"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard contentType == "application/json" || contentType.hasPrefix("application/json;") else {
            return .rejected(status: "415 Unsupported Media Type", errorCode: "invalid_content_type")
        }

        // 5. Require matching 256-bit pairing token via constant-time comparison.
        let presentedToken = (parsed.headers["x-screenprivacy-token"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !expectedToken.isEmpty, constantTimeEquals(presentedToken, expectedToken.lowercased()) else {
            return .rejected(status: "401 Unauthorized", errorCode: "unauthorized")
        }

        return .allowed(origin: origin)
    }

    nonisolated static func isAllowedExtensionOrigin(_ origin: String) -> Bool {
        let lower = origin.lowercased()
        if lower.hasPrefix("chrome-extension://") {
            let extID = String(lower.dropFirst("chrome-extension://".count))
            return extID.count == 32 && extID.allSatisfy { $0 >= "a" && $0 <= "p" }
        }
        if lower.hasPrefix("moz-extension://") {
            let extID = String(lower.dropFirst("moz-extension://".count))
            return UUID(uuidString: extID) != nil
        }
        return false
    }

    nonisolated static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count, !aBytes.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }

    // MARK: - Authenticated Routing

    private func routeRequest(method: String, path: String, body: String) -> (status: String, data: Data) {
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
        case ("POST", "/api/heartbeat"):
            if jsonBody["browser"] == nil {
                browserNames = ["Google Chrome"]
                recordHeartbeat(browserName: "Google Chrome", tabProtected: tabProtected)
            }
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        case ("POST", "/api/toggle"):
            onToggleProtection?()
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        case ("POST", "/api/select-profile"):
            if let idStr = jsonBody["profileId"] as? String, let uuid = UUID(uuidString: idStr) {
                store.selectProfile(id: uuid)
            }
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        case ("POST", "/api/terms/add"):
            if let raw = jsonBody["term"] as? String {
                let term = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxTermLength))
                if !term.isEmpty {
                    var terms = store.userTerms
                    if terms.count < Self.maxUserTermsCount && !terms.contains(where: { $0.caseInsensitiveCompare(term) == .orderedSame }) {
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
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        case ("POST", "/api/terms/remove"):
            if let raw = jsonBody["term"] as? String {
                var terms = store.userTerms
                terms.removeAll { $0.caseInsensitiveCompare(raw) == .orderedSame }
                store.userTerms = terms
            }
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        case ("POST", "/api/style"):
            if let rawStyle = jsonBody["blurStyle"] as? String, let s = BlurStyle(rawValue: rawStyle) {
                store.blurStyle = s
            }
            if let intensity = jsonBody["blurIntensity"] as? Double {
                store.blurIntensity = max(4, min(50, intensity))
            }
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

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
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        case ("POST", "/api/app-filter"):
            if let rawMode = jsonBody["appFilterMode"] as? String,
               let mode = AppFilterMode(rawValue: rawMode) {
                store.appFilterMode = mode
            }
            return ("200 OK", encodeStatePayload(forBrowserNames: browserNames))

        default:
            let err = Data("{\"ok\":false,\"error\":\"not_found\"}".utf8)
            return ("404 Not Found", err)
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

    nonisolated static func parseHeaderBlock(_ headerBlock: String) -> (method: String, path: String, headers: [String: String]) {
        let lines = headerBlock.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? ""
        let tokens = firstLine.split(separator: " ")
        let method = tokens.first.map(String.init) ?? ""
        let fullPath = tokens.dropFirst().first.map(String.init) ?? "/"
        let cleanPath = fullPath.split(separator: "?").first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                headers[key] = val
            }
        }
        return (method, cleanPath, headers)
    }

    nonisolated private static func sendJSONError(
        status: String,
        code: String,
        on connection: NWConnection,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let body = Data("{\"ok\":false,\"error\":\"\(code)\"}".utf8)
        sendResponse(status: status, body: body, on: connection, completion: completion)
    }

    /// Deliberately omits all `Access-Control-Allow-*` CORS headers — websites are never allowed to read bridge responses.
    nonisolated private static func sendResponse(
        status: String,
        body: Data,
        on connection: NWConnection,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var packet = Data(headers.utf8)
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
            completion?()
        })
    }
}
