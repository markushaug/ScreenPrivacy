# Security & Privacy Policy

ScreenPrivacy is built around an **on-device** architecture with strict local-bridge authentication.

## Threat Model & Architecture Guarantees

- **Zero telemetry or cloud processing:** ScreenPrivacy never transmits screen content, text, URLs, usage analytics, or device identifiers to any server.
- **Authenticated loopback-only extension bridge:** Binding to `127.0.0.1` alone does **not** prevent websites open in a browser from sending requests to localhost. To defend against cross-site localhost reads, CSRF, DNS rebinding, and unauthorized local clients, `Sources/ScreenPrivacy/Bridge/LocalBridgeServer.swift` enforces six layers together:
  1. **Loopback bind only:** listens strictly on `127.0.0.1:49381` (not LAN-reachable).
  2. **Zero CORS headers:** omits all `Access-Control-Allow-*` headers and rejects `OPTIONS` and `GET` requests with `405 Method Not Allowed`. The Chrome extension uses Manifest V3 `host_permissions` instead of CORS.
  3. **Strict `Host` check:** accepts only `Host: 127.0.0.1:49381`, blocking DNS rebinding.
  4. **Strict `Origin` & `Sec-Fetch-Site` checks:** accepts only browser extension origins (`chrome-extension://<32-char-id>` / `moz-extension://<uuid>`) and rejects all websites (`http://`, `https://`, `file://`, `null`), missing `Origin` headers, and non-`none` `Sec-Fetch-Site` headers with `403 Forbidden`.
  5. **Strict `Content-Type` & resource caps:** requires `application/json` (blocking HTML form CSRF with `415`), enforces a 64 KB body limit (`413`), a 3-second read deadline, and a 16-connection concurrency cap (blocking local slowloris DoS).
  6. **256-bit Pairing Token (`X-ScreenPrivacy-Token`):** cryptographically random token stored at `~/Library/Application Support/ScreenPrivacy/bridge-token` with POSIX `0600` permissions, compared in constant time (`401 Unauthorized` on mismatch), and stored strictly inside the extension service worker (`spBridgeToken`)—never broadcast to webpage content scripts. Users can regenerate the token anytime in **Browser → Regenerate** to invalidate prior pairings.
- **Verified GitHub Releases auto-updater:** `Sources/ScreenPrivacy/Updates/UpdateChecker.swift` performs an optional `GET https://api.github.com/repos/markushaug/ScreenPrivacy/releases/latest` check (at most once per 24 hours, or on demand). Disable automatic checks in **Settings → Updates** for strictly zero outbound traffic. Before installing an update, ScreenPrivacy pins all downloads and HTTP redirects strictly to official HTTPS GitHub release hosts, fails closed if published SHA-256 checksum verification fails, stages inside an owner-only `0700` directory, verifies `CFBundleIdentifier == com.markus.screenprivacy`, verifies Apple Developer ID code signing pinned to the running app’s exact `TeamIdentifier`, and validates Apple Gatekeeper notarization (`spctl --assess --type execute`).
- **ReDoS & oversized-input defenses:** Custom regexes are length-capped (256 chars) and checked for nested-quantifier catastrophic backtracking in both Swift (`CustomRegexDetector.swift`) and JavaScript (`BrowserExtension/content.js`), and built-in detectors cap maximum text length per scanned element.
- **Ephemeral screen frames:** `ScreenCaptureKit` frames are processed in memory by Apple Vision and immediately discarded—never written to disk or transmitted.
- **Browser address bar isolation:** Chromium intentionally forbids extensions from modifying or concealing the address bar UI/domain (anti-phishing protection). ScreenPrivacy masks the URL bar via macOS Accessibility geometry (`AXTextField`) rather than altering browser navigation or intercepting network requests.

## Limitations

- **Not a formal DLP / compliance boundary:** On native macOS apps, PDFs, and images, redaction relies on Accessibility trees and on-device Vision OCR. Fast scrolling, animations, unusual or very small fonts, and low-contrast text can cause brief lag or missed detections. Always double-check before sharing highly classified or regulated secrets.
- **Same-user local processes:** A malicious local process running as the same macOS user with filesystem read access could read `~/Library/Application Support/ScreenPrivacy/bridge-token` (just as it could read `UserDefaults` or screen contents directly).

## Reporting a Vulnerability

If you discover a security or privacy issue:

1. Please **do not** open a public issue with exploit details before a fix is available.
2. Report privately via [GitHub Security Advisories](https://github.com/markushaug/ScreenPrivacy/security/advisories/new) or contact Markus Haug via [haugmarkus.com](https://haugmarkus.com).

Include macOS version, browser version (if applicable), and minimal reproduction steps. We aim to acknowledge reports within 48 hours.
