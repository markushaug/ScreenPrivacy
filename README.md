<p align="center">
  <img src="Resources/logo.png" alt="ScreenPrivacy logo" width="84" height="84">
</p>

<h1 align="center">ScreenPrivacy</h1>

<p align="center">
  <strong>Keep your screen private in public and on video calls — automatically.</strong><br>
  Blur sensitive names, emails, bank balances, passwords, browser tabs, and URL bars in real time on macOS and Chrome. Free, open source, and 100% on your Mac.
</p>

<p align="center">
  <a href="https://github.com/markushaug/ScreenPrivacy/releases/latest">
    <img src="https://img.shields.io/github/v/release/markushaug/ScreenPrivacy?label=Download%20for%20Mac&style=flat-square" alt="Download for Mac">
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-black?style=flat-square&logo=apple" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Privacy-100%25%20On--Device-22c55e?style=flat-square" alt="100% On-Device">
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square" alt="GPL-3.0 License">
  </a>
</p>

<p align="center">
  <img src="docs/hero.png" alt="ScreenPrivacy hiding sensitive info, browser tabs, and URL bar on macOS and Chrome" width="900">
</p>

---

## Why ScreenPrivacy?

Working from a **café, train, flight, or open office** shouldn’t mean strangers reading your emails, revenue numbers, or client names over your shoulder. And hopping on a **video call, client demo, or screen recording** shouldn’t mean frantically closing 20 tabs first.

**ScreenPrivacy** automatically blurs what’s private across your Mac and browser — while letting **you** peek at anything just by resting your mouse over it.

- **Works in public & on calls** — Guard against shoulder surfing everywhere you work, or share your screen on Zoom, Meet, Teams, Slack, and Loom with peace of mind.
- **Hide what matters, automatically** — Blur your own custom words (names, clients, projects) plus emails, phone numbers, bank details, prices, passwords, faces, and QR codes.
- **Hide browser tabs & URL bar** — Turn all open tab names into `••••`, replace site icons with a neutral dot, and blur the address bar so nobody can tell what sites you have open.
- **Hover to peek** — Rest your pointer on any blur for half a second to read it yourself; move away and it hides again instantly.
- **Choose which apps to protect** — Protect every app on your Mac, skip apps like Notes or Spotify, or switch to **Browsers Only** in one click.
- **Saved profiles & quick blur boxes** — Switch between presets (`Default`, `Presentation`, `Browser Only`) anytime, or press `⌘⇧B` to draw a blur box over any chart, photo, or section.

<p align="center">
  <img src="docs/control-panel.png" alt="ScreenPrivacy macOS Control Panel showing app scope and browser privacy controls" width="900">
</p>

---

## Install

### 1. Download for macOS (Recommended)

1. Download **`ScreenPrivacy.dmg`** from [**Releases**](https://github.com/markushaug/ScreenPrivacy/releases/latest).
2. Open the file and drag **ScreenPrivacy** into **Applications**.
3. Open **ScreenPrivacy** and allow the macOS permissions when prompted so it can blur text and images across your apps.

> Signed and notarized with Apple, with automatic update checks built in.

**Or install with Homebrew:**

```bash
brew tap markushaug/screenprivacy https://github.com/markushaug/ScreenPrivacy
brew install --cask markushaug/screenprivacy/screenprivacy
```

### 2. Add the Browser Extension *(Chrome, Brave, Arc, Edge)*

For silky-smooth scrolling inside web pages and native browser tab hiding:

1. Open **ScreenPrivacy** → **Browser** tab → click **Install Extension…**
2. Open `chrome://extensions`, turn on **Developer mode**, and drag the **`BrowserExtension`** folder onto the page.
3. Click **Copy Token** in ScreenPrivacy (**Browser** tab) and paste it into the extension popup to pair securely.

The extension also works standalone without pairing if you only want browser redaction and tab hiding.

<p align="center">
  <img src="docs/extension-popup.png" alt="ScreenPrivacy browser extension popup in light and dark mode" width="680">
</p>

---

## Keyboard Shortcuts

| Where | Shortcut | What it does |
|---|---|---|
| **Anywhere on Mac** | `⌘ ⇧ P` | Pause or resume ScreenPrivacy |
| **Anywhere on Mac** | `⌘ ⇧ B` | Draw a blur box anywhere on screen |
| **Anywhere on Mac** | `⌘ ⇧ X` | Clear drawn screen blur boxes |
| **In Browser** | `⌥ ⇧ P` | Pause or resume protection |
| **In Browser** | `⌥ ⇧ T` | Hide or show all browser tab names |
| **In Browser** | `⌥ ⇧ B` | Draw a blur box that scrolls with the page |
| **In Browser** | `⌥ ⇧ C` | Click any image, chart, or element to blur it |

---

## Privacy First

Everything happens **100% locally on your Mac**. ScreenPrivacy never sends your screen, text, URLs, or usage data to any cloud or analytics server.

- **Authenticated local sync:** The Chrome extension pairs with the Mac app using a 256-bit Pairing Token (`X-ScreenPrivacy-Token`) with zero CORS headers and strict extension-only origin checks — websites open in your browser cannot read your hidden words or control ScreenPrivacy.
- **Optional update check only:** Checks GitHub Releases once a day for new versions (and verifies SHA-256 checksums + Apple code signatures before installing). You can turn this off anytime in **Settings → Updates** for strictly zero internet access.
- **Open source & auditable:** Anyone can inspect the full source code. See [`SECURITY.md`](SECURITY.md) for the complete threat model and privacy breakdown.

### Good to Know (Limitations)

- **OCR isn’t instant or 100% infallible:** Inside standard web pages, the Chrome extension blurs text directly in the page with zero scroll lag. Across native macOS apps, images, and PDFs, ScreenPrivacy uses macOS Accessibility and on-device OCR—which can briefly lag during fast scrolling or occasionally miss tiny, stylized, or low-contrast text. Treat ScreenPrivacy as a strong everyday safety net rather than a compliance guarantee for highly classified secrets.
- **Browser internal pages:** Chrome blocks extensions from running on `chrome://` pages and PDF viewers; the macOS app covers those automatically via Accessibility/OCR.

---

## Under the Hood *(For Developers)*

If you’re curious how ScreenPrivacy stays fast and private:

- **Native Swift 6, zero third-party dependencies** — Uses only Apple frameworks (`AppKit`, `SwiftUI`, `ScreenCaptureKit`, `Vision`, `CoreImage`, `Network`, `CryptoKit`). Inspect [`Package.swift`](Package.swift).
- **120Hz window-anchored overlays** — Combines macOS Accessibility (`AXUIElement`) with dirty-tile `ScreenCaptureKit` + Apple Vision OCR, hardware `NSVisualEffectView` blur / Metal pixelation, and exact 2D foreground window occlusion so blurs never bleed over overlapping windows.
- **Zero-lag browser companion** — Manifest V3 extension redacts text/inputs directly in the DOM, masks `document.title` and favicons natively, and syncs two-way over an authenticated, zero-CORS loopback bridge (`127.0.0.1:49381` in [`LocalBridgeServer.swift`](Sources/ScreenPrivacy/Bridge/LocalBridgeServer.swift)).
- **Custom regex rules** — Built-in live pattern tester synced across macOS and Chrome.

### Build from Source

```bash
git clone https://github.com/markushaug/ScreenPrivacy.git
cd ScreenPrivacy
make run
```

Run the test suite (Swift self-tests + browser extension tests):

```bash
make test
```

---

## Contributing & License

Contributions are welcome — see [`CONTRIBUTING.md`](CONTRIBUTING.md).

ScreenPrivacy is licensed under the **GNU General Public License v3.0** ([`LICENSE`](LICENSE)). Derivative works must stay open source under GPL-3.0; closed-source or proprietary redistribution is not permitted. For commercial licensing inquiries, reach out via [haugmarkus.com](https://haugmarkus.com).
