import AppKit
import CryptoKit
import Foundation

/// Parsed metadata for an available GitHub Release.
struct AppUpdateInfo: Equatable, Sendable {
    let version: String
    let tagName: String
    let title: String
    let releaseNotes: String
    let releaseURL: URL
    let dmgDownloadURL: URL?
    let dmgFileName: String?
    let checksumsURL: URL?
}

/// Live state published to Settings, menu bar items, and update banners.
enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(AppUpdateInfo)
    case downloading(progress: Double)
    case verifying
    case installing
    case error(String)
}

/// Pure semver & GitHub Release parsing helpers (Sendable & unit-tested via `--self-test`).
enum UpdateVersionHelper {
    /// Compares two semantic version strings (ignoring leading `v` and any `-prerelease` suffix).
    /// Returns `true` strictly when `candidate` is newer than `current`.
    static func isNewer(candidate: String, than current: String) -> Bool {
        let a = parseComponents(candidate)
        let b = parseComponents(current)
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    static func normalizedVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if let dash = s.firstIndex(of: "-") {
            s = String(s[..<dash])
        }
        return s
    }

    private static func parseComponents(_ raw: String) -> [Int] {
        normalizedVersion(raw)
            .split(separator: ".")
            .map { Int($0.filter(\.isNumber)) ?? 0 }
    }

    /// Parses a GitHub Releases `/releases/latest` JSON payload into `AppUpdateInfo`.
    static func parseGitHubReleaseJSON(_ data: Data) -> AppUpdateInfo? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = obj["tag_name"] as? String,
              let htmlURLStr = obj["html_url"] as? String,
              let releaseURL = URL(string: htmlURLStr) else {
            return nil
        }

        if (obj["draft"] as? Bool) == true || (obj["prerelease"] as? Bool) == true {
            return nil
        }

        let version = normalizedVersion(tagName)
        guard !version.isEmpty else { return nil }

        let title = (obj["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (obj["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var dmgURL: URL?
        var dmgName: String?
        var checksumsURL: URL?

        if let assets = obj["assets"] as? [[String: Any]] {
            for asset in assets {
                guard let name = asset["name"] as? String,
                      let dlStr = asset["browser_download_url"] as? String,
                      let url = URL(string: dlStr),
                      isAllowedGitHubDownloadURL(url) else {
                    continue
                }
                let lower = name.lowercased()
                if lower.hasSuffix(".dmg") && dmgURL == nil {
                    dmgURL = url
                    dmgName = name
                } else if lower.contains("checksum") && lower.hasSuffix(".txt") && checksumsURL == nil {
                    checksumsURL = url
                }
            }
        }

        return AppUpdateInfo(
            version: version,
            tagName: tagName,
            title: (title?.isEmpty == false) ? title! : "ScreenPrivacy v\(version)",
            releaseNotes: body,
            releaseURL: releaseURL,
            dmgDownloadURL: dmgURL,
            dmgFileName: dmgName,
            checksumsURL: checksumsURL
        )
    }

    /// Parses `shasum -a 256` output (`<64-hex>  <filename>`) to find the expected hash for `fileName`.
    static func expectedSHA256(forFileName fileName: String, in checksumsText: String) -> String? {
        let targetLower = fileName.lowercased()
        for rawLine in checksumsText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            let name = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if hash.count == 64 && hash.allSatisfy(\.isHexDigit) && name == targetLower {
                return hash
            }
        }
        return nil
    }

    static func isAllowedGitHubDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "github.com"
            || host == "api.github.com"
            || host == "objects.githubusercontent.com"
            || host == "release-assets.githubusercontent.com"
            || host == "codeload.github.com"
    }

    /// Parses `TeamIdentifier=XXXXXXXXXX` from `codesign -dv` stderr output.
    static func extractTeamIdentifier(fromCodesignOutput output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if value.count == 10 && value != "not set" && value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    return value
                }
            }
        }
        return nil
    }
}

/// Zero-dependency GitHub Releases updater with SHA-256 verification, Apple code-signature verification,
/// atomic `.app` replacement, and automatic relaunch.
///
/// Privacy:
/// - Only contacts `https://api.github.com/repos/markushaug/screenprivacy/releases/latest`.
/// - Sends zero telemetry, zero identifiers, and can be disabled completely in Settings -> Updates.
@MainActor
final class UpdateChecker: NSObject, ObservableObject {
    static let shared = UpdateChecker()

    static let repoOwner = "markushaug"
    static let repoName = "ScreenPrivacy"
    static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
    static let releasesPageURL = URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases")!

    @Published private(set) var state: UpdateState = .idle
    @Published private(set) var lastCheckedAt: Date?
    @Published var isBannerDismissed: Bool = false

    private let defaults = UserDefaults.standard
    private let lastCheckKey = "lastUpdateCheckTimestamp_v1"
    private let autoCheckInterval: TimeInterval = 24 * 60 * 60
    private var activeTask: Task<Void, Never>?

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2.0"
    }

    var availableUpdate: AppUpdateInfo? {
        if case let .available(info) = state { return info }
        return nil
    }

    private override init() {
        super.init()
        let ts = defaults.double(forKey: lastCheckKey)
        if ts > 0 {
            lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
    }

    /// Runs a quiet background check on launch if automatic checks are enabled and >= 24h elapsed.
    func scheduleAutomaticCheckIfNeeded() {
        guard SettingsStore.shared.checkForUpdatesAutomatically else { return }
        if let last = lastCheckedAt, Date().timeIntervalSince(last) < autoCheckInterval {
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, SettingsStore.shared.checkForUpdatesAutomatically else { return }
            self.checkForUpdates(userInitiated: false)
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        if case .checking = state { return }
        if case .downloading = state { return }
        if case .verifying = state { return }
        if case .installing = state { return }

        if userInitiated {
            isBannerDismissed = false
        }
        state = .checking

        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var req = URLRequest(url: Self.latestReleaseAPIURL)
                req.timeoutInterval = 12
                req.cachePolicy = .reloadIgnoringLocalCacheData
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                req.setValue("ScreenPrivacy/\(self.currentVersion)", forHTTPHeaderField: "User-Agent")

                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    throw UpdateError.network("Unexpected response from GitHub.")
                }

                if http.statusCode == 404 {
                    self.recordCheckTimestamp()
                    self.state = userInitiated ? .upToDate(currentVersion: self.currentVersion) : .idle
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    throw UpdateError.network("GitHub returned HTTP \(http.statusCode).")
                }

                guard let release = UpdateVersionHelper.parseGitHubReleaseJSON(data) else {
                    self.recordCheckTimestamp()
                    self.state = userInitiated ? .upToDate(currentVersion: self.currentVersion) : .idle
                    return
                }

                self.recordCheckTimestamp()
                if UpdateVersionHelper.isNewer(candidate: release.version, than: self.currentVersion) {
                    self.isBannerDismissed = false
                    self.state = .available(release)
                } else {
                    self.state = userInitiated ? .upToDate(currentVersion: self.currentVersion) : .idle
                }
            } catch is CancellationError {
                self.state = .idle
            } catch {
                if userInitiated {
                    self.state = .error(error.localizedDescription)
                } else {
                    self.state = .idle
                }
            }
        }
    }

    /// Downloads the signed DMG from GitHub Releases, verifies SHA-256 + Apple code signature,
    /// swaps the installed `ScreenPrivacy.app`, and relaunches automatically.
    func downloadAndInstall(_ update: AppUpdateInfo) {
        guard let dmgURL = update.dmgDownloadURL,
              UpdateVersionHelper.isAllowedGitHubDownloadURL(dmgURL) else {
            NSWorkspace.shared.open(update.releaseURL)
            return
        }

        state = .downloading(progress: 0.02)
        activeTask?.cancel()
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ScreenPrivacyUpdate-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: tempDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )

                let fileName = update.dmgFileName ?? "ScreenPrivacy-v\(update.version).dmg"
                let dmgDest = tempDir.appendingPathComponent(fileName)

                // 1. Download DMG with live progress (all redirects restricted to HTTPS GitHub hosts)
                try await self.downloadFile(from: dmgURL, to: dmgDest) { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        self?.state = .downloading(progress: fraction)
                    }
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dmgDest.path)

                // 2. Verify SHA-256 against published checksums.txt (fail closed when checksums asset exists)
                self.state = .verifying
                if let checksumsURL = update.checksumsURL {
                    guard UpdateVersionHelper.isAllowedGitHubDownloadURL(checksumsURL) else {
                        try? FileManager.default.removeItem(at: tempDir)
                        throw UpdateError.verification("Refused untrusted checksums URL.")
                    }
                    let csData = try await self.fetchPinnedGitHubData(from: checksumsURL)
                    guard let csText = String(data: csData, encoding: .utf8),
                          let expected = UpdateVersionHelper.expectedSHA256(forFileName: fileName, in: csText) else {
                        try? FileManager.default.removeItem(at: tempDir)
                        throw UpdateError.verification("Could not find SHA-256 checksum for \(fileName) — aborted for safety.")
                    }
                    let actual = try await Task.detached(priority: .userInitiated) {
                        try Self.sha256Hex(ofFileAt: dmgDest)
                    }.value
                    guard actual == expected else {
                        try? FileManager.default.removeItem(at: tempDir)
                        throw UpdateError.verification("SHA-256 checksum mismatch — aborted for safety.")
                    }
                }

                // 3. Mount DMG read-only & verify bundle ID, Developer ID signing team, and Apple notarization
                let mountPoint = tempDir.appendingPathComponent("mount", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: mountPoint,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )

                let mountOK = await Task.detached(priority: .userInitiated) {
                    Self.runProcess("/usr/bin/hdiutil", [
                        "attach", dmgDest.path,
                        "-mountpoint", mountPoint.path,
                        "-nobrowse", "-readonly", "-quiet"
                    ]) == 0
                }.value

                guard mountOK else {
                    try? FileManager.default.removeItem(at: tempDir)
                    throw UpdateError.verification("Could not mount downloaded disk image.")
                }

                let mountedApp = mountPoint.appendingPathComponent("ScreenPrivacy.app")
                guard FileManager.default.fileExists(atPath: mountedApp.path) else {
                    _ = Self.runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet", "-force"])
                    try? FileManager.default.removeItem(at: tempDir)
                    throw UpdateError.verification("Disk image did not contain ScreenPrivacy.app.")
                }

                let bundleID = Bundle(url: mountedApp)?.bundleIdentifier
                guard bundleID == "com.markus.screenprivacy" else {
                    _ = Self.runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet", "-force"])
                    try? FileManager.default.removeItem(at: tempDir)
                    throw UpdateError.verification("Unexpected bundle identifier in downloaded app.")
                }

                let expectedTeamID = Self.currentBundleTeamIdentifier() ?? "UQRGU2BFFE"
                let verificationError: String? = await Task.detached(priority: .userInitiated) {
                    let requirement = "anchor apple generic and identifier \"com.markus.screenprivacy\" and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.13] and certificate leaf[subject.OU] = \"\(expectedTeamID)\""
                    guard Self.runProcess("/usr/bin/codesign", [
                        "--verify", "--deep", "--strict", "-R", requirement, mountedApp.path
                    ]) == 0 else {
                        return "Code signature / Apple Developer Team verification failed — aborted for safety."
                    }
                    guard Self.runProcess("/usr/sbin/spctl", [
                        "--assess", "--type", "execute", mountedApp.path
                    ]) == 0 else {
                        return "Apple Gatekeeper / notarization verification failed — aborted for safety."
                    }
                    return nil
                }.value
                if let verificationError {
                    _ = Self.runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet", "-force"])
                    try? FileManager.default.removeItem(at: tempDir)
                    throw UpdateError.verification(verificationError)
                }

                // 4. Determine target installation path (must be a real .app bundle we can write to)
                let currentBundleURL = Bundle.main.bundleURL
                let targetAppURL: URL
                if currentBundleURL.pathExtension == "app",
                   FileManager.default.isWritableFile(atPath: currentBundleURL.deletingLastPathComponent().path),
                   !currentBundleURL.path.contains("/.build/") {
                    targetAppURL = currentBundleURL
                } else {
                    // Running from dev build or read-only volume: detach mount and open the verified DMG for manual drag
                    _ = Self.runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet", "-force"])
                    NSWorkspace.shared.open(dmgDest)
                    self.state = .available(update)
                    return
                }

                // 5. Launch detached atomic swap + relaunch helper, then quit cleanly
                self.state = .installing
                let scriptURL = tempDir.appendingPathComponent("apply-update.sh")
                let pid = ProcessInfo.processInfo.processIdentifier
                let script = """
                #!/bin/sh
                set -e
                PID="$1"
                SRC_APP="$2"
                DST_APP="$3"
                MOUNT_DIR="$4"
                TEMP_DIR="$5"

                # Wait up to 15s for the current process to exit cleanly
                i=0
                while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
                  sleep 0.1
                  i=$((i + 1))
                done

                STAGE_APP="${DST_APP}.updating"
                BACKUP_APP="${DST_APP}.backup"
                rm -rf "$STAGE_APP" "$BACKUP_APP"
                ditto "$SRC_APP" "$STAGE_APP"

                if [ -d "$DST_APP" ]; then
                  mv "$DST_APP" "$BACKUP_APP"
                fi
                if mv "$STAGE_APP" "$DST_APP"; then
                  rm -rf "$BACKUP_APP"
                else
                  [ -d "$BACKUP_APP" ] && mv "$BACKUP_APP" "$DST_APP"
                fi

                /usr/bin/hdiutil detach "$MOUNT_DIR" -quiet -force 2>/dev/null || true
                rm -rf "$TEMP_DIR" 2>/dev/null || true
                open "$DST_APP"
                """
                try script.write(to: scriptURL, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

                let helper = Process()
                helper.executableURL = URL(fileURLWithPath: "/bin/sh")
                helper.arguments = [
                    scriptURL.path,
                    "\(pid)",
                    mountedApp.path,
                    targetAppURL.path,
                    mountPoint.path,
                    tempDir.path
                ]
                helper.standardOutput = FileHandle.nullDevice
                helper.standardError = FileHandle.nullDevice
                try helper.run()

                NSApp.terminate(nil)
            } catch is CancellationError {
                self.state = .available(update)
            } catch {
                self.state = .error(error.localizedDescription)
            }
        }
    }

    private func recordCheckTimestamp() {
        let now = Date()
        lastCheckedAt = now
        defaults.set(now.timeIntervalSince1970, forKey: lastCheckKey)
    }

    private func fetchPinnedGitHubData(from url: URL) async throws -> Data {
        final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest,
                completionHandler: @escaping (URLRequest?) -> Void
            ) {
                if let target = request.url, UpdateVersionHelper.isAllowedGitHubDownloadURL(target) {
                    completionHandler(request)
                } else {
                    completionHandler(nil)
                }
            }
        }

        let delegate = RedirectGuardDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("ScreenPrivacy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw UpdateError.network("Failed to fetch release checksums from GitHub.")
        }
        return data
    }

    private func downloadFile(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let onProgress: @Sendable (Double) -> Void
            var continuation: CheckedContinuation<URL, Error>?
            let destination: URL

            init(destination: URL, onProgress: @escaping @Sendable (Double) -> Void) {
                self.destination = destination
                self.onProgress = onProgress
            }

            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest,
                completionHandler: @escaping (URLRequest?) -> Void
            ) {
                if let target = request.url, UpdateVersionHelper.isAllowedGitHubDownloadURL(target) {
                    completionHandler(request)
                } else {
                    completionHandler(nil)
                }
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64,
                totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                guard totalBytesExpectedToWrite > 0 else { return }
                let fraction = min(1.0, max(0.02, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
                onProgress(fraction)
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didFinishDownloadingTo location: URL
            ) {
                do {
                    if let http = downloadTask.response as? HTTPURLResponse,
                       !(200...299).contains(http.statusCode) {
                        throw UpdateError.network("Download failed with HTTP \(http.statusCode).")
                    }
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation?.resume(returning: destination)
                    continuation = nil
                } catch {
                    continuation?.resume(throwing: error)
                    continuation = nil
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error, let cont = continuation {
                    cont.resume(throwing: error)
                    continuation = nil
                }
            }
        }

        let delegate = ProgressDelegate(destination: destination, onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            delegate.continuation = cont
            var req = URLRequest(url: url)
            req.setValue("ScreenPrivacy/\(currentVersion)", forHTTPHeaderField: "User-Agent")
            session.downloadTask(with: req).resume()
        }
    }

    nonisolated private static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 65_536)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func currentBundleTeamIdentifier() -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        proc.arguments = ["-dv", Bundle.main.bundleURL.path]
        let pipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = pipe
        do {
            try proc.run()
            proc.waitUntilExit()
            let errData = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let text = String(data: errData, encoding: .utf8) else { return nil }
            return UpdateVersionHelper.extractTeamIdentifier(fromCodesignOutput: text)
        } catch {
            return nil
        }
    }

    @discardableResult
    nonisolated private static func runProcess(_ path: String, _ args: [String]) -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return -1
        }
    }
}

private enum UpdateError: LocalizedError {
    case network(String)
    case verification(String)

    var errorDescription: String? {
        switch self {
        case .network(let msg): return msg
        case .verification(let msg): return msg
        }
    }
}
