# Changelog

All notable changes to ScreenPrivacy are documented in this file.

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
