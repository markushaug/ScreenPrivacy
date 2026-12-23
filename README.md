<p align="center">
  <img src="Resources/logo.png" alt="ScreenPrivacy logo" width="84" height="84">
</p>

<h1 align="center">ScreenPrivacy</h1>

<p align="center">
  <strong>Real-time, 100% on-device screen &amp; browser redaction for macOS.</strong><br>
  Protect against shoulder surfing in public (cafés, flights, trains, offices) and stay safe on video calls, demos, and screen recordings — automatically blurring sensitive info, browser tabs, URL bars, and custom areas.
</p>

<p align="center">
  <a href="https://github.com/markushaug/ScreenPrivacy/releases/latest">
    <img src="https://img.shields.io/github/v/release/markushaug/ScreenPrivacy?label=Download%20DMG&style=flat-square" alt="Latest Release">
  </a>
  <a href="https://github.com/markushaug/ScreenPrivacy/actions/workflows/ci.yml">
    <img src="https://img.shields.io/github/actions/workflow/status/markushaug/ScreenPrivacy/ci.yml?branch=main&style=flat-square&label=CI" alt="CI Status">
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-black?style=flat-square&logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Privacy-100%25%20On--Device-22c55e?style=flat-square" alt="100% On-Device">
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square" alt="GPL-3.0 License">
  </a>
</p>

<p align="center">
  <img src="docs/hero.png" alt="ScreenPrivacy blurring sensitive data in Chrome with hidden tab names, masked URL bar, and live synced companion extension" width="900">
</p>

---

## Why ScreenPrivacy?

Whether you’re **working in public** (cafés, flights, trains, coworking spaces — guarding against shoulder surfing) or **sharing your screen** on video calls, client demos, livestreams, and recordings, sensitive details like client names, bank balances, emails, API keys, and browser tabs are constantly exposed.

**ScreenPrivacy** blurs sensitive information across your entire Mac **and** your browser automatically at 120Hz — while **Hover-to-Peek** lets you quietly reveal any blurred item for yourself just by resting your cursor on it. Built natively in Swift 6 with zero third-party dependencies and zero telemetry.

- **120Hz Native macOS Engine** — Accessibility + `ScreenCaptureKit` + Apple Vision OCR with window-anchored tracking, hardware `NSVisualEffectView` blur / Metal pixelate, and exact foreground occlusion (blurs never bleed over overlapping windows).
- **Zero-Lag Chrome Companion Extension** — Redacts webpage text, inputs, images, and drawn blur boxes directly in the DOM so pages scroll smoothly with zero overlay lag (works in Chrome, Brave, Arc, Edge, Vivaldi, and Opera).
- **Native Browser Tab & URL Privacy** — Independently hide all open browser tab names (`••••`) and site icons (neutral dot) natively inside the Chrome extension, plus an Accessibility-locked mask for the full browser URL bar across Chrome, Brave, Arc, Edge, Safari, and Firefox.
- **Per-Profile App Scope (`All Apps` / `Browsers Only` / `Only Selected`)** — Exclude apps like Notes or Spotify, restrict protection to selected apps, or flip on **Browsers Only** (directly from either macOS or the Chrome extension popup) to skip all native apps completely.
- **Smart Auto-Detection + Custom Rules** — Built-in detectors for emails, API keys/secrets, phone numbers, Luhn-validated credit cards, IBANs, currency amounts, IP addresses, faces, QR codes, custom words, and custom regular expressions with a live tester.
- **Hover-to-Peek & Drag-to-Blur** — Hold your cursor over any blur to peek briefly, or press `⌘⇧B` to pin a blur box over any chart, photo, or widget.

<p align="center">
  <img src="docs/control-panel.png" alt="ScreenPrivacy macOS Control Panel showing Apps include/exclude scope and Browser tab & URL privacy settings" width="900">
</p>

---

## Install

### Option 1: Download Signed & Notarized DMG (Recommended)

1. Download the latest **`ScreenPrivacy-vX.Y.Z.dmg`** from [**GitHub Releases**](https://github.com/markushaug/ScreenPrivacy/releases/latest).
2. Open the DMG and drag **ScreenPrivacy** into **Applications**.
3. Launch ScreenPrivacy and allow **Accessibility** (and **Screen Recording** for OCR/images) when prompted.

> Official release DMGs are signed with an Apple Developer ID (Hardened Runtime) and notarized by Apple — zero Gatekeeper warnings.

### Option 2: Homebrew

```bash
brew tap markushaug/screenprivacy https://github.com/markushaug/ScreenPrivacy
brew install --cask markushaug/screenprivacy/screenprivacy
```

### Option 3: Chrome / Brave / Arc / Edge Extension

The Manifest V3 extension syncs two-way with ScreenPrivacy.app over localhost (`127.0.0.1:49381`), and also works standalone for webpage redaction and native tab name/icon hiding.

1. In ScreenPrivacy.app, open the **Browser** tab and click **Install Extension…** — or grab **`ScreenPrivacy-Chrome-Extension-vX.Y.Z.zip`** from Releases.
2. Open `chrome://extensions` and turn on **Developer mode**.
3. Drag the **`BrowserExtension`** folder directly onto `chrome://extensions` (or click **Load unpacked**).

<p align="center">
  <img src="docs/extension-popup.png" alt="ScreenPrivacy Chrome Extension popup in Light Mode and Dark Mode" width="680">
</p>

### Option 4: Build from Source

Zero external packages — pure Swift 6 + Apple system frameworks (`AppKit`, `SwiftUI`, `ScreenCaptureKit`, `Vision`, `CoreImage`, `Network`).

```bash
git clone https://github.com/markushaug/ScreenPrivacy.git
cd screenprivacy
make run
```

---

## 100% On-Device & Auditable Privacy

ScreenPrivacy requests two high-trust macOS permissions, so the entire codebase is open source and designed to be audited in minutes:

| Permission | Why it’s requested | Required? |
|---|---|---|
| **Accessibility** | Reads visible native UI text positions and locks onto browser URL address bars with zero OCR overhead. | Recommended |
| **Screen Recording** | Captures display frames locally via `ScreenCaptureKit` for on-device Apple Vision OCR (images, terminals, PDFs), faces, and QR codes. | Optional (for OCR/images) |

- **Zero telemetry or cloud processing.** No analytics, no crash reporters, no license servers, no cloud OCR.
- **Optional GitHub Releases auto-updater.** Checks `api.github.com/repos/markushaug/ScreenPrivacy/releases/latest` at most once per day (can be turned off in **Settings → Updates** for strictly zero outbound requests), and verifies SHA-256 checksums + Apple code signatures before installing (`Sources/ScreenPrivacy/Updates/UpdateChecker.swift`).
- **Zero third-party dependencies.** Inspect [`Package.swift`](Package.swift) — only Apple system frameworks.
- **Loopback-only extension bridge.** Inspect [`Sources/ScreenPrivacy/Bridge/LocalBridgeServer.swift`](Sources/ScreenPrivacy/Bridge/LocalBridgeServer.swift) — binds strictly to `127.0.0.1:49381`.

See [`SECURITY.md`](SECURITY.md) and [`BrowserExtension/PRIVACY.md`](BrowserExtension/PRIVACY.md) for the full threat model and privacy disclosure.

---

## Keyboard Shortcuts

| Scope | Shortcut | Action |
|---|---|---|
| **macOS (Global)** | `⌘ ⇧ P` | Pause or resume protection |
| **macOS (Global)** | `⌘ ⇧ B` | Draw a window-locked blur box anywhere on screen |
| **macOS (Global)** | `⌘ ⇧ X` | Clear all drawn screen blur boxes |
| **Chrome Extension** | `⌥ ⇧ P` | Pause or resume protection |
| **Chrome Extension** | `⌥ ⇧ T` | Hide or show all browser tab names |
| **Chrome Extension** | `⌥ ⇧ B` | Draw a page-scrolling blur box on the current webpage |
| **Chrome Extension** | `⌥ ⇧ C` | Click any image, chart, or element on the page to blur it |

---

## Automated Releases (GitHub Actions + Apple Notarization)

Pushing a version tag (`git tag v1.2.0 && git push origin v1.2.0`) automatically runs [`.github/workflows/release.yml`](.github/workflows/release.yml) on `macos-15` to:
1. Run `swift build`, `--self-test`, and Chrome extension unit tests (`scripts/test_extension.mjs`).
2. Sign `ScreenPrivacy.app` with Hardened Runtime (`Developer ID Application`) and package `ScreenPrivacy-vX.Y.Z.dmg` + `ScreenPrivacy-Chrome-Extension-vX.Y.Z.zip`.
3. Notarize & staple the DMG with Apple (`xcrun notarytool` + `xcrun stapler` + `spctl`).
4. Publish the GitHub Release with SHA-256 checksums and auto-update `Casks/screenprivacy.rb` on `main`.

### Required GitHub Repository Secrets

Add these 5 secrets under **Settings → Secrets and variables → Actions**:

| Secret | Description |
|---|---|
| `DEVELOPER_ID_CERTIFICATE_BASE64` | Export your `Developer ID Application` cert + private key as `.p12` from Keychain Access, then run `base64 -i cert.p12 \| pbcopy`. |
| `DEVELOPER_ID_CERTIFICATE_PASSWORD` | Password used when exporting the `.p12` file. |
| `APPLE_ID` | Your Apple Developer account email. |
| `APPLE_TEAM_ID` | Your 10-character Apple Developer Team ID. |
| `APPLE_APP_SPECIFIC_PASSWORD` | App-specific password generated at [appleid.apple.com](https://appleid.apple.com). |

You can also run everything locally with `make release` (or `make dmg` for a local non-notarized test DMG).

---

## Project Layout

```text
Sources/ScreenPrivacy/
├── Bridge/        # Loopback-only 127.0.0.1:49381 HTTP bridge to the browser extension
├── Capture/       # AccessibilityScanner (incl. browser URL bar), ScreenStreamEngine, OCRScanner, LiveTracker
├── Detection/     # RuleDetector, UserTermDetector, CustomRegexDetector, NERDetector, DetectionPipeline
├── Overlay/       # Click-through 120Hz NSVisualEffectView / Metal pixelate overlay windows
├── Permissions/   # Accessibility & Screen Recording permission helpers
├── Settings/      # PrivacyProfile store, AppFilterMode & 5-tab SwiftUI Control Panel
└── Updates/       # Optional GitHub Releases updater (SHA-256 + codesign verified)
BrowserExtension/  # Manifest V3 companion extension (DOM redaction + native tab name/icon hiding)
Casks/             # Homebrew Cask formula (screenprivacy.rb)
scripts/           # bundle.sh, package_extension.sh, release.sh, test_extension.mjs
```

---

## Contributing & License

Contributions are welcome — see [`CONTRIBUTING.md`](CONTRIBUTING.md).

ScreenPrivacy is open-source software licensed under the **GNU General Public License v3.0** ([`LICENSE`](LICENSE)).

- You are free to use, audit, modify, and redistribute ScreenPrivacy under the terms of GPL-3.0.
- Derivative works must remain open source under GPL-3.0 — repackaging ScreenPrivacy as a closed-source or proprietary product is not permitted.
- For commercial or alternative licensing inquiries, contact **Markus Haug** via [haugmarkus.com](https://haugmarkus.com).
