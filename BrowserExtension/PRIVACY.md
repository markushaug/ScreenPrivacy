# Chrome Web Store Privacy Disclosure — ScreenPrivacy

## Single Purpose
ScreenPrivacy automatically blurs or redacts user-configured sensitive words, custom regular expressions, personal identifiers (emails, phone numbers, keys, payment details), and browser tab names & icons on web pages — protecting against shoulder surfing in public as well as during video calls, demos, and screen recordings.

## Data Usage & Privacy
- **100% Local Processing**: All text matching and DOM redaction happen locally inside the user's browser.
- **Zero External Network Calls**: The extension never transmits browsing history, page content, or user settings to any external server, analytics service, or third party.
- **Optional Authenticated Localhost Companion Sync**: If the open-source `ScreenPrivacy` macOS desktop app is running locally on the same machine, the user can pair the extension using a 256-bit Pairing Token (`X-ScreenPrivacy-Token`, stored strictly in the extension service worker and never exposed to web pages) to sync redaction rules over loopback (`http://127.0.0.1:49381`).

## Permission Justifications (for CWS Dashboard)
- `storage`: Stores the user's redaction preferences and per-site manual blur selectors locally in `chrome.storage.local`.
- `scripting` & `<all_urls>`: Applies redaction styles immediately across open web pages so sensitive data is hidden without requiring manual tab reloads.
- `activeTab`: Allows the user to trigger interactive "Draw Blur Box" or "Click Element" redaction on the current tab.
- `alarms`: Keeps local companion sync responsive when MV3 service workers idle.
