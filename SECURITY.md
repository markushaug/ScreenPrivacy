# Security & Privacy Policy

ScreenPrivacy is built around a strict **100% on-device** architecture.

## Threat Model & Architecture Guarantees

- **Zero telemetry or cloud processing:** ScreenPrivacy never transmits screen content, text, URLs, usage analytics, or device identifiers to any server.
- **Optional GitHub Releases update checks:** `Sources/ScreenPrivacy/Updates/UpdateChecker.swift` performs an optional `GET https://api.github.com/repos/markushaug/ScreenPrivacy/releases/latest` check (at most once per 24 hours, or on demand). You can disable automatic checks in **Settings → Updates** for strictly zero outbound traffic. Before applying an update, ScreenPrivacy restricts downloads to HTTPS GitHub release hosts, verifies the published SHA-256 checksum, checks `CFBundleIdentifier == com.markus.screenprivacy`, and runs `codesign --verify --deep --strict`.
- **Localhost-only extension bridge:** `Sources/ScreenPrivacy/Bridge/LocalBridgeServer.swift` binds strictly to `127.0.0.1:49381` (loopback only, never reachable over LAN or the internet) to sync redaction rules, profiles, and browser chrome privacy toggles with `BrowserExtension/`.
- **Ephemeral screen frames:** `ScreenCaptureKit` frames are processed in memory by Apple Vision (`VNRecognizeTextRequest`, face/barcode detectors) and immediately discarded — frames are never written to disk or transmitted.
- **Browser address bar isolation:** Chromium intentionally forbids extensions from modifying or concealing the address bar UI/domain (anti-phishing protection). ScreenPrivacy masks the URL bar exclusively via macOS Accessibility geometry (`AXTextField`) rather than altering browser navigation or intercepting network requests.

## Reporting a Vulnerability

If you discover a security or privacy issue (for example, unintended data leakage, a bypass in loopback binding, or a crash/DoS vector in regex or OCR handling):

1. Please **do not** open a public issue with exploit details before a fix is available.
2. Report privately via [GitHub Security Advisories](https://github.com/markushaug/ScreenPrivacy/security/advisories/new) or contact Markus Haug via [haugmarkus.com](https://haugmarkus.com).

Include macOS version, browser version (if applicable), and minimal reproduction steps. We aim to acknowledge reports within 48 hours.
