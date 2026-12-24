# ScreenPrivacy Browser Extension

Clean-room Manifest V3 companion extension for **ScreenPrivacy for macOS** (also works standalone).

## Option 1: Load Unpacked (Open Source / Local Dev)
1. Open `chrome://extensions` in Chrome, Brave, Arc, or Edge.
2. Enable **Developer mode** (top right).
3. Drag and drop this `BrowserExtension` folder onto the page (or click **Load unpacked** and select `BrowserExtension`).

When **ScreenPrivacy.app** is running on your Mac, paste your one-time **Pairing Token** (found in **ScreenPrivacy → Browser tab**) into the extension popup to connect over authenticated loopback (`http://127.0.0.1:49381`) and sync your Saved Profiles, Words to Hide, Custom Regexes, Tab Name/Icon Hiding, URL Bar Masking, and Blur Style in real time.

## Option 2: Package for Chrome Web Store
From the repository root, run:

```bash
make extension-zip
```

This produces a clean `build/ScreenPrivacy-Chrome-Extension-v1.2.1.zip` ready to upload directly to the Chrome Web Store Developer Dashboard. See `PRIVACY.md` for Chrome Web Store privacy disclosures.

---

© Markus Haug · [haugmarkus.com](https://haugmarkus.com)
