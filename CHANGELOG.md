# Changelog

All notable changes to ScreenPrivacy are documented in this file.

## [1.2.1] — Local Bridge Security Hardening & Modular Refactor

### Security
- **Hardened local browser bridge (`127.0.0.1:49381`)** against cross-site localhost reads, CSRF, DNS rebinding, and unauthorized local callers:
  - Removed all `Access-Control-Allow-*` CORS headers and rejected `OPTIONS` and `GET` requests (`405 Method Not Allowed`).
  - Added strict `Host: 127.0.0.1:49381` validation, strict `Origin` allowlisting (`chrome-extension://[a-p]{32}` / `moz-extension://...` only), and `Content-Type: application/json` enforcement.
  - Added mandatory 256-bit cryptographic **Pairing Token** authentication (`X-ScreenPrivacy-Token`, constant-time verified, persisted `0600` in Application Support, stored strictly inside the extension service worker and never exposed to content scripts) with Copy & Regenerate controls in **Browser** settings and the Chrome extension popup.
  - Replaced default catch-all route with `404 Not Found` and added full HTTP body buffering + 64 KB size cap.
- **Hardened GitHub Releases auto-updater (`UpdateChecker.swift`)**:
  - Pinned download & HTTP redirect hosts strictly to official HTTPS GitHub release domains.
  - Made SHA-256 checksum verification fail-closed whenever a checksums asset is published.
  - Added Apple Developer ID `TeamIdentifier` designated-requirement verification (`codesign --verify --deep --strict -R ...`) plus Apple Gatekeeper notarization assessment (`spctl --assess --type execute`) and `0700` staging directory permissions.
- **ReDoS & hot-path hardening**:
  - Added nested-quantifier ReDoS validation and 256-char pattern caps to `CustomRegexDetector.swift` and `BrowserExtension/content.js`, and fixed quadratic backtracking in the built-in credit-card regex.
  - Added per-connection 3s timeout, 16-connection cap, `Sec-Fetch-Site` check, and term input bounds to `LocalBridgeServer.swift`.
  - Cached `NSDataDetector` in `RuleDetector.swift` and fixed per-window move tracking in `WindowRegistry.swift`.
- Updated `SECURITY.md` with the accurate localhost threat model and added a **Limitations** section to `README.md`.

### Changed
- Split `LiveTracker.swift` into four focused files (`LiveTracker.swift`, `LiveTracker+Composition.swift`, `LiveTracker+Vision.swift`, `LiveTracker+InputAndAX.swift`) and split `SettingsView.swift` into `SettingsModel.swift`, `SettingsView.swift`, and per-tab views under `Sources/ScreenPrivacy/Settings/Tabs/`.

## [1.2.0] — Initial Public Open-Source Release

### Added
- **Organized 5-Tab macOS Control Panel** (`Redact`, `Apps`, `Browser`, `Profiles`, `Settings`) with a quick profile switcher pill in the header.
- **Per-Profile App Scope Filtering**: choose `All Apps` (with an exclusion list), `Browsers Only`, or `Only Selected` (with an inclusion list), complete with a live Open Apps quick-toggle grid, native `/Applications` picker, and synced `Browsers only` toggle in the Chrome extension popup.
- **Native Browser Tab & Icon Hiding (Chrome Extension)**: independent toggles to mask all open browser tab titles (`••••`) and site favicons with a neutral dot, surviving dynamic SPA updates and restoring originals instantaneously (`⌥⇧T`).
- **Accessibility-Locked Browser URL Bar Mask**: locks a 120Hz window-anchored blur/pixelate/bar patch directly onto the browser’s native address bar (`AXTextField`) across Chrome, Brave, Arc, Edge, Safari, Firefox, Vivaldi, Opera, Zen, and Orion—toggled from either ScreenPrivacy.app or the Chrome extension.
- **120Hz Real-Time macOS Redaction Engine**: Accessibility + ScreenCaptureKit + Apple Vision OCR + Metal pixelate + hardware `NSVisualEffectView` blur + exact 2D foreground window occlusion + Hover-to-Peek + drag-to-blur Custom Areas (`⌘⇧B`).
- **Zero-Lag Manifest V3 Chrome Companion Extension**: in-DOM redaction, page-scrolling drawn blur boxes (`⌥⇧B`), click-to-blur element picker (`⌥⇧C`), and loopback-only (`127.0.0.1:49381`) two-way sync.
- **Saved Profiles & Custom Regular Expressions**: per-profile settings synced across macOS and Chrome, plus a live regex tester.
- **Built-In GitHub Releases Auto-Updater**: checks `markushaug/ScreenPrivacy` GitHub Releases (optional, zero telemetry), verifies SHA-256 checksums + Apple code signature + bundle ID, and installs & relaunches seamlessly.
- **Signed & Notarized DMG + Homebrew Cask + Automated GitHub Actions Release Pipeline**.
