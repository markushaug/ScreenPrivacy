import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import SwiftUI

/// Command-line diagnostics and end-to-end verification tests for ScreenPrivacy.
@MainActor
enum Diagnostics {
    private static var settingsControllerHolder: SettingsWindowController?

    static func run(_ args: [String]) -> Bool {
        if args.contains("--self-test") {
            selfTest()
            return true
        }
        if args.contains("--benchmark") {
            benchmark()
            return true
        }
        if args.contains("--show-settings") {
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            let controller = SettingsWindowController()
            controller.show()
            settingsControllerHolder = controller
            return true
        }
        if let idx = args.firstIndex(of: "--snapshot-ui") {
            let outDir = (idx + 1 < args.count && !args[idx + 1].hasPrefix("--")) ? args[idx + 1] : "/tmp/sp-snapshots"
            let demoMode = args.contains("--demo")
            captureControlPanelSnapshots(to: outDir, demoMode: demoMode)
            return true
        }
        if args.contains("--diagnose") {
            diagnoseFrontmost()
            return true
        }
        return false
    }

    static func selfTest() {
        var failures = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                print("  [PASS] \(message)")
            } else {
                print("  [FAIL] \(message)")
                failures += 1
            }
        }

        print("=== 1. Detection Pipeline & OCR Phantom-Space Tolerance ===")
        let fixtures: [(String, SensitiveCategory)] = [
            ("Contact me at alice@example.com or +49 151 23456789.", .email),
            ("Card 4111 1111 1111 1111 expires soon.", .creditCard),
            ("IBAN DE89 3704 0044 0532 0130 00 for the transfer.", .iban),
            ("SSN 078-05-1120 and host 203.0.113.50", .ssn),
            ("OpenAI key sk-proj-1234567890abcdefghijklmnop", .secret),
            ("Visit https://alexrivera.example.com/dashboard", .userTerm),
            ("OCR split email: alex@example. com right here", .userTerm),
            ("OCR split code: ACC 6524 JG4 in terminal", .userTerm),
            ("Revenue this month: € 14.280,50 and $9,420.00", .currency),
            ("Bank debit: -142,50 € and € -4.200,50", .currency),
            ("Alex Rivera met Tim Cook at Apple Park.", .userTerm)
        ]
        let pipeline = DetectionPipeline(
            userTerms: ["Alex", "Rivera", "alex@example.com", "ACC6524JG4"],
            enabledCategories: Set(SensitiveCategory.allCases),
            matchInsideWords: true
        )
        for (text, expectedCat) in fixtures {
            let el = ScreenElement(text: text, frame: CGRect(x: 100, y: 500, width: 800, height: 22), source: .accessibility)
            let hits = pipeline.regions(for: [el])
            expect(hits.contains { $0.category == expectedCat }, "Detected \(expectedCat.rawValue) in: \(text)")
        }

        // Verify adjacent same-line boxes `[Alex]` + `[Rivera]` fuse into ONE single smooth pill!
        let adjacentEl = ScreenElement(
            text: "Hello Alex Rivera welcome back",
            frame: CGRect(x: 100, y: 500, width: 420, height: 22),
            source: .accessibility
        )
        let termOnlyPipeline = DetectionPipeline(
            userTerms: ["Alex", "Rivera"],
            enabledCategories: [.userTerm],
            matchInsideWords: true
        )
        let mergedHits = termOnlyPipeline.regions(for: [adjacentEl])
        expect(mergedHits.count == 1, "Adjacent boxes [Alex] + [Rivera] merged into \(mergedHits.count) single smooth pill")

        // Verify Custom Regex rules (including case-insensitive & zero-length safety guard)
        let customPipeline = DetectionPipeline(
            userTerms: [],
            enabledCategories: [],
            customRegexes: [
                CustomRegexRule(name: "Order ID", pattern: #"ORD-\d{4,}"#, isCaseInsensitive: true),
                CustomRegexRule(name: "Zero-len guard", pattern: #"a*"#, isCaseInsensitive: true)
            ]
        )
        let rxElement = ScreenElement(
            text: "Processing invoice ord-98412 today",
            frame: CGRect(x: 100, y: 500, width: 380, height: 22),
            source: .accessibility
        )
        let rxHits = customPipeline.regions(for: [rxElement])
        expect(rxHits.contains { $0.category == .customRegex }, "Custom Regex ORD-\\d{4,} matched case-insensitively and survived zero-len guard")

        print("\n=== 2. Retina Dark-Mode Terminal & Synthetic Image OCR ===")
        let displayRect = CGRect(x: 0, y: 0, width: 1512, height: 982)
        if let termImg = renderDarkTerminalRetinaImage(width: 3024, height: 1964) {
            let ocr = OCRScanner()
            let accRes = ocr.scan(
                cgImage: termImg,
                displayCocoaFrame: displayRect,
                roi: CGRect(x: 0, y: 0, width: 1, height: 1),
                mode: .accurate,
                pipeline: pipeline
            )
            expect(accRes.regions.count >= 4, "Retina dark-mode Terminal accurate OCR found \(accRes.regions.count) hits in \(Int(accRes.durationMs))ms")

            let fastRes = ocr.scan(
                cgImage: termImg,
                displayCocoaFrame: displayRect,
                roi: CGRect(x: 0, y: 0.5, width: 1.0, height: 0.5),
                mode: .fast,
                pipeline: pipeline
            )
            expect(fastRes.regions.count >= 3, "Retina dark-mode Terminal fast ROI OCR found \(fastRes.regions.count) hits in \(Int(fastRes.durationMs))ms")
        } else {
            expect(false, "Failed to render dark-mode terminal test image")
        }

        print("\n=== 3. Window Anchoring & Exact 2D Rectangle Subtraction Occlusion ===")
        let backWin = WindowSnapshot(
            windowID: 101, ownerPID: 10, ownerName: "Preview",
            frame: CGRect(x: 100, y: 100, width: 600, height: 500),
            quartzFrame: CGRect(x: 100, y: 300, width: 600, height: 500),
            zIndex: 1, layer: 0
        )
        let frontWin = WindowSnapshot(
            windowID: 202, ownerPID: 20, ownerName: "Terminal",
            frame: CGRect(x: 300, y: 100, width: 500, height: 500),
            quartzFrame: CGRect(x: 300, y: 300, width: 500, height: 500),
            zIndex: 0, layer: 0
        )
        let snapshots = [frontWin, backWin]
        let anchor = WindowAnchor(rect: CGRect(x: 200, y: 400, width: 180, height: 24), in: backWin)
        let movedBackWin = CGRect(x: 150, y: -30, width: 600, height: 600)
        let resolvedMoved = anchor.resolvedFrame(in: movedBackWin)
        expect(abs(resolvedMoved.minX - 250) < 0.1 && abs(resolvedMoved.maxY - 394) < 0.1,
               "Top-left anchor stays locked across drag + bottom resize")

        let partialPatch = CGRect(x: 200, y: 400, width: 180, height: 24)
        let partialPieces = WindowRegistry.visiblePieces(for: partialPatch, ownerWindow: backWin, orderedSnapshots: snapshots)
        expect(partialPieces.count == 1 && abs(partialPieces[0].minX - 200) < 0.1 && abs(partialPieces[0].width - 100) < 0.1,
               "Partial occlusion subtracted cleanly -> visible piece \(partialPieces)")

        let coveredPatch = CGRect(x: 350, y: 400, width: 100, height: 24)
        let coveredPieces = WindowRegistry.visiblePieces(for: coveredPatch, ownerWindow: backWin, orderedSnapshots: snapshots)
        expect(coveredPieces.isEmpty, "Fully covered patch produces 0 visible pieces")

        print("\n=== 4. Dense TileDiffer, Pixel Scroll Estimator & Metal GPU Blur ===")
        if let (pb1, pb2) = makeScrolledPixelBuffers(width: 1280, height: 720, shiftUpPx: 28) {
            let differ = TileDiffer()
            let r1 = differ.analyze(pixelBuffer: pb1, displayCocoaHeight: 720, estimateScroll: true)
            let r2 = differ.analyze(pixelBuffer: pb1, displayCocoaHeight: 720, estimateScroll: true)
            expect(r1.dirtyROI == CGRect(x: 0, y: 0, width: 1, height: 1), "TileDiffer initial frame = full ROI")
            expect(r2.dirtyROI == nil, "TileDiffer identical second frame = nil (0% OCR waste)")

            // Continuous 4-strip projection works on the VERY FIRST scrolled frame!
            let differScroll = TileDiffer()
            _ = differScroll.analyze(pixelBuffer: pb1, displayCocoaHeight: 720, estimateScroll: false)
            let rScrolled1 = differScroll.analyze(pixelBuffer: pb2, displayCocoaHeight: 720, estimateScroll: true)
            expect(rScrolled1.dirtyROI != nil && abs(rScrolled1.measuredScrollDY - 28) <= 2.0,
                   "Scroll Frame #1 measured exact dy=\(String(format: "%.1f", rScrolled1.measuredScrollDY))pt (expected ~28pt)")

            // Also verify auto-scroll (estimateScroll == false, e.g. Terminal/Spacebar) detects large scroll cleanly!
            if let (_, pb3) = makeScrolledPixelBuffers(width: 1280, height: 720, shiftUpPx: 56) {
                let rAutoScroll = differScroll.analyze(pixelBuffer: pb3, displayCocoaHeight: 720, estimateScroll: false)
                expect(abs(rAutoScroll.measuredScrollDY - 28) <= 2.0,
                       "Auto-scroll (no scrollWheel event) measured exact dy=\(String(format: "%.1f", rAutoScroll.measuredScrollDY))pt")
            }

            let renderer = ScreenBackdropRenderer()
            let patch = RenderPatch(
                id: UUID(),
                frame: CGRect(x: 100, y: 100, width: 220, height: 40),
                category: .userTerm,
                displayID: CGMainDisplayID()
            )
            let blurCrops = renderer.renderPatchCrops(
                patches: [patch], from: pb1,
                displayCocoaFrame: CGRect(x: 0, y: 0, width: 1280, height: 720),
                style: .blur, intensity: 20
            )
            let pixCrops = renderer.renderPatchCrops(
                patches: [patch], from: pb1,
                displayCocoaFrame: CGRect(x: 0, y: 0, width: 1280, height: 720),
                style: .pixelate, intensity: 20
            )
            expect(blurCrops[patch.pieceKey] != nil, "Metal CIGaussianBlur patch crop rendered")
            expect(pixCrops[patch.pieceKey] != nil, "Metal CIPixellate patch crop rendered")

            // Verify DirtyTileMask cluster isolation: top-left spinner + bottom-right cursor
            // splits into 2 small ROIs and NEVER invalidates stationary text in the middle!
            var bits = [Bool](repeating: false, count: 24 * 16)
            bits[1 * 24 + 1] = true     // top-left corner tile
            bits[14 * 24 + 22] = true   // bottom-right corner tile
            let mask = DirtyTileMask(cols: 24, rows: 16, mask: bits)
            let clusters = mask.compactVisionROIs()
            let disp = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let centerText = CGRect(x: 500, y: 420, width: 160, height: 24)
            expect(clusters.count == 2, "Separated corner blinks split into \(clusters.count) tight ROIs instead of full-screen")
            expect(!mask.intersects(cocoaRect: centerText, in: disp), "Stationary center text on clean tiles stays 100% locked")
            expect(BoxMerger.isWithinStationaryDeadband(
                existing: CGRect(x: 200, y: 400, width: 120, height: 24),
                incoming: CGRect(x: 203, y: 398, width: 119, height: 25)
            ), "Spatial deadband locks stationary boxes against 1-4pt Vision variance")
        } else {
            expect(false, "Failed to allocate test CVPixelBuffers")
        }

        print("\n=== 5. Browser Chrome Privacy Profile & Browser Detection ===")
        let legacyProfileJSON = """
        {
          "id": "11111111-2222-3333-4444-555555555555",
          "name": "Legacy",
          "userTerms": ["Acme"],
          "enabledCategories": ["email"]
        }
        """
        if let legacyData = legacyProfileJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(PrivacyProfile.self, from: legacyData) {
            expect(
                !decoded.hideBrowserTabNames
                    && !decoded.hideBrowserTabIcons
                    && !decoded.hideBrowserAddressBar
                    && decoded.appFilterMode == .allExceptExcluded
                    && decoded.excludedApps.isEmpty
                    && decoded.includedApps.isEmpty,
                "Legacy PrivacyProfile JSON migrates with browser hiding off and appFilterMode = allExceptExcluded"
            )
        } else {
            expect(false, "Failed to decode legacy PrivacyProfile JSON")
        }

        let roundTripProfile = PrivacyProfile(
            name: "Demo",
            userTerms: ["Secret"],
            enabledCategories: [.userTerm],
            hideBrowserTabNames: true,
            hideBrowserTabIcons: true,
            hideBrowserAddressBar: true,
            appFilterMode: .onlyIncluded,
            excludedApps: ["Notes"],
            includedApps: ["Google Chrome", "Slack"]
        )
        if let encoded = try? JSONEncoder().encode(roundTripProfile),
           let decoded = try? JSONDecoder().decode(PrivacyProfile.self, from: encoded) {
            expect(
                decoded.hideBrowserTabNames
                    && decoded.hideBrowserTabIcons
                    && decoded.hideBrowserAddressBar
                    && decoded.appFilterMode == .onlyIncluded
                    && decoded.excludedApps == ["Notes"]
                    && decoded.includedApps == ["Google Chrome", "Slack"],
                "PrivacyProfile round-trips browser privacy flags and app include/exclude filter"
            )
        } else {
            expect(false, "Failed to round-trip PrivacyProfile with browser privacy flags")
        }

        let excludeFilter = AppFilterConfig(mode: .allExceptExcluded, excludedApps: ["Notes", "Spotify"], includedApps: [])
        expect(
            excludeFilter.shouldProtect(appName: "Google Chrome")
                && excludeFilter.shouldProtect(appName: "Terminal")
                && !excludeFilter.shouldProtect(appName: "notes")
                && !excludeFilter.shouldProtect(appName: "Spotify"),
            "AppFilterConfig (.allExceptExcluded) skips excluded apps case-insensitively"
        )

        let browserOnlyFilter = AppFilterConfig(mode: .browsersOnly, excludedApps: [], includedApps: [])
        expect(
            browserOnlyFilter.shouldProtect(appName: "Google Chrome")
                && browserOnlyFilter.shouldProtect(appName: "Safari")
                && browserOnlyFilter.shouldProtect(appName: "Arc")
                && !browserOnlyFilter.shouldProtect(appName: "Terminal")
                && !browserOnlyFilter.shouldProtect(appName: "Slack"),
            "AppFilterConfig (.browsersOnly) protects browsers only and skips native apps"
        )

        let includeFilter = AppFilterConfig(mode: .onlyIncluded, excludedApps: [], includedApps: ["Google Chrome", "Slack"])
        expect(
            includeFilter.shouldProtect(appName: "google chrome")
                && includeFilter.shouldProtect(appName: "Slack")
                && !includeFilter.shouldProtect(appName: "Terminal")
                && !includeFilter.shouldProtect(appName: "Safari"),
            "AppFilterConfig (.onlyIncluded) protects only explicitly included apps"
        )

        expect(
            AccessibilityScanner.isBrowserApp(ownerName: "Google Chrome")
                && AccessibilityScanner.isBrowserApp(ownerName: "Brave Browser")
                && AccessibilityScanner.isBrowserApp(ownerName: "Arc")
                && AccessibilityScanner.isBrowserApp(ownerName: "Safari")
                && AccessibilityScanner.isBrowserApp(ownerName: "Firefox")
                && !AccessibilityScanner.isBrowserApp(ownerName: "Terminal")
                && !AccessibilityScanner.isBrowserApp(ownerName: "Finder"),
            "Browser owner detection accurately identifies supported macOS browsers"
        )
        expect(SensitiveCategory.browserAddressBar.isVisualBlock, "browserAddressBar category is marked isVisualBlock")

        print("\n=== 6. GitHub Releases Updater Version & Checksum Parsing ===")
        expect(
            UpdateVersionHelper.isNewer(candidate: "v1.3.0", than: "1.2.0")
                && UpdateVersionHelper.isNewer(candidate: "1.2.10", than: "1.2.2")
                && !UpdateVersionHelper.isNewer(candidate: "1.2.0", than: "1.2.0")
                && !UpdateVersionHelper.isNewer(candidate: "1.1.9", than: "1.2.0"),
            "UpdateVersionHelper semver comparison handles v-prefix and multi-digit segments"
        )
        let sampleReleaseJSON = """
        {
          "tag_name": "v1.3.0",
          "name": "ScreenPrivacy v1.3.0",
          "body": "Faster OCR and bug fixes.",
          "html_url": "https://github.com/markushaug/ScreenPrivacy/releases/tag/v1.3.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "ScreenPrivacy-v1.3.0.dmg",
              "browser_download_url": "https://github.com/markushaug/ScreenPrivacy/releases/download/v1.3.0/ScreenPrivacy-v1.3.0.dmg"
            },
            {
              "name": "checksums-v1.3.0.txt",
              "browser_download_url": "https://github.com/markushaug/ScreenPrivacy/releases/download/v1.3.0/checksums-v1.3.0.txt"
            }
          ]
        }
        """
        if let relData = sampleReleaseJSON.data(using: .utf8),
           let parsed = UpdateVersionHelper.parseGitHubReleaseJSON(relData) {
            expect(
                parsed.version == "1.3.0"
                    && parsed.dmgFileName == "ScreenPrivacy-v1.3.0.dmg"
                    && parsed.dmgDownloadURL != nil
                    && parsed.checksumsURL != nil,
                "GitHub Release JSON parser extracts version, DMG asset, and checksums asset"
            )
        } else {
            expect(false, "Failed to parse sample GitHub Release JSON")
        }
        let sampleChecksums = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef  ScreenPrivacy-v1.3.0.dmg\n"
        expect(
            UpdateVersionHelper.expectedSHA256(forFileName: "ScreenPrivacy-v1.3.0.dmg", in: sampleChecksums)
                == "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "SHA-256 checksum parser extracts matching DMG hash"
        )
        expect(
            UpdateVersionHelper.isAllowedGitHubDownloadURL(URL(string: "https://github.com/markushaug/ScreenPrivacy/releases/download/v1.3.0/ScreenPrivacy-v1.3.0.dmg")!)
                && UpdateVersionHelper.isAllowedGitHubDownloadURL(URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/foo.dmg")!)
                && !UpdateVersionHelper.isAllowedGitHubDownloadURL(URL(string: "https://raw.githubusercontent.com/evil/repo/main/foo.dmg")!)
                && !UpdateVersionHelper.isAllowedGitHubDownloadURL(URL(string: "http://evil.example.com/ScreenPrivacy.dmg")!),
            "Updater download URL allowlist only accepts exact HTTPS GitHub release hosts"
        )
        let sampleCodesign = """
        Executable=/Applications/ScreenPrivacy.app/Contents/MacOS/ScreenPrivacy
        Identifier=com.markus.screenprivacy
        Authority=Developer ID Application: Example Dev (UQRGU2BFFE)
        TeamIdentifier=UQRGU2BFFE
        """
        expect(
            UpdateVersionHelper.extractTeamIdentifier(fromCodesignOutput: sampleCodesign) == "UQRGU2BFFE"
                && UpdateVersionHelper.extractTeamIdentifier(fromCodesignOutput: "TeamIdentifier=not set") == nil,
            "TeamIdentifier parser extracts valid 10-char Apple Team ID and rejects ad-hoc 'not set'"
        )

        print("\n=== 7. Local Bridge Security & ReDoS Protection ===")
        expect(
            CustomRegexRule.validate(#"ORD-\d{4,}"#) == nil
                && CustomRegexRule.validate(#"CUST-[A-Z]{2}\d{6}"#) == nil
                && CustomRegexRule.validate(#"(a+)+$"#) != nil
                && CustomRegexRule.validate(#"(\w*)*"#) != nil
                && CustomRegexRule.validate(#"(a+){2,}"#) != nil
                && CustomRegexRule.validate(String(repeating: "a", count: 300)) != nil,
            "CustomRegexRule.validate rejects ReDoS nested quantifiers & >256-char patterns while accepting valid rules"
        )
        let adversarialDigits = String(repeating: "4 ", count: 2000) + "X"
        let tCard0 = CFAbsoluteTimeGetCurrent()
        _ = RuleDetector().matches(in: adversarialDigits, enabled: [.creditCard])
        let cardElapsedMs = (CFAbsoluteTimeGetCurrent() - tCard0) * 1000
        expect(cardElapsedMs < 50, "RuleDetector credit-card scan stays linear-time on adversarial digit input (\(Int(cardElapsedMs))ms)")

        let testToken = LocalBridgeServer.generateRandomHexToken(byteCount: 32)
        let validExtOrigin = "chrome-extension://abcdefghijklmnopabcdefghijklmnop"
        let validHeaders = [
            "host": "127.0.0.1:49381",
            "origin": validExtOrigin,
            "content-type": "application/json",
            "x-screenprivacy-token": testToken
        ]
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/heartbeat", headers: validHeaders, body: "{}"),
                expectedToken: testToken
            ) == .allowed(origin: validExtOrigin),
            "Authenticated Chrome extension POST with valid Host, Origin, Content-Type & 256-bit token is allowed"
        )
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "GET", path: "/api/state", headers: validHeaders, body: ""),
                expectedToken: testToken
            ) == .rejected(status: "405 Method Not Allowed", errorCode: "method_not_allowed"),
            "GET requests to local bridge are rejected with 405"
        )
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "OPTIONS", path: "/api/heartbeat", headers: validHeaders, body: ""),
                expectedToken: testToken
            ) == .rejected(status: "405 Method Not Allowed", errorCode: "method_not_allowed"),
            "OPTIONS CORS preflight requests are rejected with 405"
        )
        var websiteHeaders = validHeaders
        websiteHeaders["origin"] = "https://evil.example.com"
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/heartbeat", headers: websiteHeaders, body: "{}"),
                expectedToken: testToken
            ) == .rejected(status: "403 Forbidden", errorCode: "invalid_origin"),
            "Website Origin (https://evil.example.com) is rejected with 403"
        )
        var crossSiteHeaders = validHeaders
        crossSiteHeaders["sec-fetch-site"] = "cross-site"
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/heartbeat", headers: crossSiteHeaders, body: "{}"),
                expectedToken: testToken
            ) == .rejected(status: "403 Forbidden", errorCode: "invalid_fetch_site"),
            "Sec-Fetch-Site: cross-site is rejected with 403"
        )
        var missingOriginHeaders = validHeaders
        missingOriginHeaders.removeValue(forKey: "origin")
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/heartbeat", headers: missingOriginHeaders, body: "{}"),
                expectedToken: testToken
            ) == .rejected(status: "403 Forbidden", errorCode: "invalid_origin"),
            "Missing Origin header is rejected with 403"
        )
        var rebindHeaders = validHeaders
        rebindHeaders["host"] = "evil.example.com:49381"
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/heartbeat", headers: rebindHeaders, body: "{}"),
                expectedToken: testToken
            ) == .rejected(status: "403 Forbidden", errorCode: "invalid_host"),
            "DNS-rebinding Host header is rejected with 403"
        )
        var formCSRFHeaders = validHeaders
        formCSRFHeaders["content-type"] = "text/plain"
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/toggle", headers: formCSRFHeaders, body: "{}"),
                expectedToken: testToken
            ) == .rejected(status: "415 Unsupported Media Type", errorCode: "invalid_content_type"),
            "Non-JSON Content-Type (form CSRF) is rejected with 415"
        )
        var wrongTokenHeaders = validHeaders
        wrongTokenHeaders["x-screenprivacy-token"] = String(repeating: "0", count: 64)
        expect(
            LocalBridgeServer.validateRequest(
                ParsedBridgeHTTPRequest(method: "POST", path: "/api/heartbeat", headers: wrongTokenHeaders, body: "{}"),
                expectedToken: testToken
            ) == .rejected(status: "401 Unauthorized", errorCode: "unauthorized"),
            "Invalid pairing token is rejected with 401"
        )

        print("\n=== Self-test finished with \(failures) failure(s) ===")
        if failures > 0 { exit(1) }
    }

    static func benchmark() {
        guard let termImg = renderDarkTerminalRetinaImage(width: 3024, height: 1964) else { return }
        let pipeline = DetectionPipeline(
            userTerms: ["Alex", "alex@example.com", "ACC6524JG4"],
            enabledCategories: Set(SensitiveCategory.allCases)
        )
        let ocr = OCRScanner()
        let rect = CGRect(x: 0, y: 0, width: 1512, height: 982)

        _ = ocr.scan(cgImage: termImg, displayCocoaFrame: rect, mode: .fast, pipeline: pipeline)
        _ = ocr.scan(cgImage: termImg, displayCocoaFrame: rect, mode: .accurate, pipeline: pipeline)

        let fastFull = ocr.scan(cgImage: termImg, displayCocoaFrame: rect, mode: .fast, pipeline: pipeline)
        let fastROI = ocr.scan(cgImage: termImg, displayCocoaFrame: rect, roi: CGRect(x: 0, y: 0.5, width: 0.6, height: 0.5), mode: .fast, pipeline: pipeline)
        let accROI = ocr.scan(cgImage: termImg, displayCocoaFrame: rect, roi: CGRect(x: 0, y: 0.5, width: 0.6, height: 0.5), mode: .accurate, pipeline: pipeline)
        let accFull = ocr.scan(cgImage: termImg, displayCocoaFrame: rect, mode: .accurate, pipeline: pipeline)

        let snaps = WindowRegistry.captureSnapshots(excludingWindowIDs: [])
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<50 { _ = WindowRegistry.fastRefreshBounds(of: snaps) }
        let cgsAvg = ((CFAbsoluteTimeGetCurrent() - t0) * 1000) / 50.0

        print(String(format: "CGSGetWindowBounds (%d wins):     %.3fms", snaps.count, cgsAvg))
        print(String(format: "Retina 2x fast full:             %.1fms (%d hits)", fastFull.durationMs, fastFull.regions.count))
        print(String(format: "Retina 2x fast 30%% ROI:          %.1fms (%d hits)", fastROI.durationMs, fastROI.regions.count))
        print(String(format: "Retina 2x accurate 30%% ROI:      %.1fms (%d hits)", accROI.durationMs, accROI.regions.count))
        print(String(format: "Retina 2x accurate full:         %.1fms (%d hits)", accFull.durationMs, accFull.regions.count))
    }

    static func diagnoseFrontmost() {
        let permissions = PermissionsManager()
        print("Permissions: Accessibility=\(permissions.isAccessibilityTrusted), ScreenRecording=\(permissions.isScreenRecordingAuthorized)")
        print("Scanning visible windows in 2s…")

        let scanner = AccessibilityScanner()
        let settings = SettingsStore.shared
        let pipeline = DetectionPipeline(
            userTerms: settings.userTerms.isEmpty ? ["Alex"] : settings.userTerms,
            enabledCategories: Set(SensitiveCategory.allCases),
            matchInsideWords: settings.matchInsideWords
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            let snapshots = WindowRegistry.captureSnapshots(excludingWindowIDs: [])
            print("\n=== \(snapshots.count) visible windows (front-to-back) ===")
            for w in snapshots.prefix(10) {
                print(String(format: "  z=%d wid=%u pid=%d %@ (%.0f,%.0f %.0fx%.0f)",
                             w.zIndex, w.windowID, w.ownerPID, w.ownerName,
                             w.frame.minX, w.frame.minY, w.frame.width, w.frame.height))
            }

            let elements = scanner.scanAllVisibleWindows(snapshots: snapshots)
            let regions = pipeline.regions(for: elements)
            print("\n=== AX scan: \(elements.count) text elements -> \(regions.count) sensitive regions ===")
            for r in regions.prefix(30) {
                print(String(format: "  [%@] wid=%@ (%.0f,%.0f %.0fx%.0f)",
                             r.category.rawValue, r.windowID.map(String.init) ?? "none",
                             r.frame.minX, r.frame.minY, r.frame.width, r.frame.height))
            }
            NSApp.terminate(nil)
        }
    }

    private static var snapshotWindows: [NSWindow] = []

    /// Renders every tab of the native macOS Control Panel to crisp 2x Retina PNGs for UI review / README docs.
    private static func captureControlPanelSnapshots(to outputDir: String, demoMode: Bool = false) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let fm = FileManager.default
        try? fm.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

        let tabs: [(Int, ControlPanelTab)] = [
            (1, .redact),
            (2, .apps),
            (3, .browser),
            (4, .profiles),
            (5, .settings)
        ]

        func captureNext(_ index: Int) {
            guard index < tabs.count else {
                snapshotWindows.removeAll()
                NSApp.terminate(nil)
                return
            }
            let (num, tab) = tabs[index]
            let hosting = NSHostingController(rootView: SettingsView(initialTab: tab, demoMode: demoMode))
            let win = NSWindow(contentViewController: hosting)
            win.title = "ScreenPrivacy"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            win.setContentSize(NSSize(width: 580, height: 620))
            win.center()
            snapshotWindows = [win]
            win.orderFrontRegardless()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                let outPath = (outputDir as NSString).appendingPathComponent("control-panel-\(num)-\(tab.rawValue).png")
                let wid = win.windowNumber
                var captured = false

                // Prefer native WindowServer capture (includes real macOS titlebar, traffic lights & shadow)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                proc.arguments = ["-l", "\(wid)", "-x", outPath]
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                    if proc.terminationStatus == 0,
                       let attrs = try? fm.attributesOfItem(atPath: outPath),
                       let size = attrs[.size] as? NSNumber, size.intValue > 4096 {
                        captured = true
                    }
                }

                // Fallback: offscreen AppKit view rasterization at 2x Retina
                if !captured, let contentView = win.contentView {
                    let bounds = contentView.bounds
                    if let rep = NSBitmapImageRep(
                        bitmapDataPlanes: nil,
                        pixelsWide: Int(bounds.width * 2),
                        pixelsHigh: Int(bounds.height * 2),
                        bitsPerSample: 8,
                        samplesPerPixel: 4,
                        hasAlpha: true,
                        isPlanar: false,
                        colorSpaceName: .deviceRGB,
                        bytesPerRow: 0,
                        bitsPerPixel: 0
                    ) {
                        rep.size = bounds.size
                        contentView.cacheDisplay(in: bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: outPath))
                            captured = true
                        }
                    }
                }

                print("Captured \(tab.rawValue): \(captured ? outPath : "FAILED")")
                win.orderOut(nil)
                captureNext(index + 1)
            }
        }

        captureNext(0)
    }

    private static func renderDarkTerminalRetinaImage(width: Int, height: Int) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let font = NSFont.monospacedSystemFont(ofSize: 24, weight: .regular) // 12pt @ 2x Retina
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedWhite: 0.86, alpha: 1)
        ]
        let lines = [
            "alex@MacBook-Pro ~/projects/screenprivacy % ls -la",
            "TOKEN=sk-proj-1234567890abcdefghijklmnop ID=ACC6524JG4",
            "EMAIL=alex@example.com HOST=192.168.1.42",
            "Author: Alex Rivera"
        ]
        for (i, line) in lines.enumerated() {
            (line as NSString).draw(at: NSPoint(x: 120, y: height - 220 - i * 44), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }

    private static func makeScrolledPixelBuffers(width: Int, height: Int, shiftUpPx: Int) -> (CVPixelBuffer, CVPixelBuffer)? {
        let attrs = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true
        ] as CFDictionary
        var pb1: CVPixelBuffer?
        var pb2: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &pb1) == kCVReturnSuccess,
              CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &pb2) == kCVReturnSuccess,
              let b1 = pb1, let b2 = pb2 else { return nil }

        var pattern = [UInt8](repeating: 20, count: height + 200)
        var rng: UInt64 = 987654321
        for y in 0..<pattern.count {
            rng = rng &* 6364136223846793005 &+ 1
            pattern[y] = UInt8((rng >> 56) % 210)
        }

        CVPixelBufferLockBaseAddress(b1, [])
        CVPixelBufferLockBaseAddress(b2, [])
        let bpr = CVPixelBufferGetBytesPerRow(b1)
        if let p1 = CVPixelBufferGetBaseAddress(b1)?.assumingMemoryBound(to: UInt8.self),
           let p2 = CVPixelBufferGetBaseAddress(b2)?.assumingMemoryBound(to: UInt8.self) {
            for y in 0..<height {
                memset(p1 + y * bpr, Int32(pattern[y]), width * 4)
                memset(p2 + y * bpr, Int32(pattern[y + shiftUpPx]), width * 4)
            }
        }
        CVPixelBufferUnlockBaseAddress(b1, [])
        CVPixelBufferUnlockBaseAddress(b2, [])
        return (b1, b2)
    }
}
