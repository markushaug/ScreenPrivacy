# Contributing to ScreenPrivacy

Contributions, bug reports, and ideas are welcome!

## Development Setup

Requirements:
- macOS 14.0 (Sonoma) or newer
- Xcode Command Line Tools (Swift 6.0+)
- Node.js (optional, for checking `BrowserExtension/*.js`)

```bash
git clone https://github.com/markushaug/ScreenPrivacy.git
cd screenprivacy

# Run build + self-test + JS syntax checks
make test

# Build & launch ScreenPrivacy.app locally
make run
```

To test Chrome extension changes:
1. Open `chrome://extensions` and enable **Developer mode**.
2. Click **Load unpacked** and select `BrowserExtension/`.
3. Click **Reload** after editing extension files.

## Guidelines

- Keep all processing **100% local and on-device** — PRs introducing analytics, telemetry, external network calls, or heavy third-party dependencies will not be accepted.
- Run `make test` before opening a pull request and ensure all self-tests pass without warnings.
- Never commit personal names, emails, tokens, or local `/Users/...` paths in fixtures or code.

## License & Contributor Grant

ScreenPrivacy is licensed under **GPL-3.0**.

By submitting a pull request or contribution to this repository, you agree that your contribution is licensed under GPL-3.0 **and** you grant the project copyright holder (Markus Haug) a perpetual, worldwide, non-exclusive, royalty-free license to also distribute your contribution in official ScreenPrivacy releases under alternative terms (such as official Mac App Store or notarized builds). You retain full copyright to your own code.

## Maintainer Releases (GitHub Actions)

Pushing a version tag (`git tag v1.2.0 && git push origin v1.2.0`) runs `.github/workflows/release.yml` to sign with Hardened Runtime, notarize & staple the DMG with Apple, package the Chrome extension ZIP, publish the GitHub Release, and update `Casks/screenprivacy.rb` on `main`.

Required repository secrets (**Settings → Secrets and variables → Actions**):
- `DEVELOPER_ID_CERTIFICATE_BASE64` (`base64 -i cert.p12 | pbcopy`)
- `DEVELOPER_ID_CERTIFICATE_PASSWORD`
- **Option A — App Store Connect API Key (recommended):** `APPLE_API_KEY_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`
- **Option B — Apple ID:** `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD`

