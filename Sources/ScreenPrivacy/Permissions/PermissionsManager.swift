import AppKit
import ApplicationServices
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Checks and requests the two permissions ScreenPrivacy needs:
/// - Screen Recording: powers persistent ScreenCaptureKit OCR, GPU blur/pixelate, and Clean Share View.
/// - Accessibility: powers instant AX text inspection, AXObserver window hooks, and global hotkey.
@MainActor
final class PermissionsManager {

    // MARK: Accessibility

    var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    func requestAccessibility() -> Bool {
        let key = "AXTrustedCheckOptionPrompt"
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Screen Recording

    /// Fast synchronous preflight check.
    var isScreenRecordingAuthorized: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Triggers BOTH `CGRequestScreenCaptureAccess()` and a real `SCShareableContent` request
    /// so macOS 15+ actually shows the system Screen Recording dialog AND registers ScreenPrivacy
    /// in System Settings -> Privacy & Security -> Screen & System Audio Recording.
    @discardableResult
    func requestScreenRecordingPrompt() async -> Bool {
        _ = CGRequestScreenCaptureAccess()
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return !content.displays.isEmpty
        } catch {
            return CGPreflightScreenCaptureAccess()
        }
    }

    /// Lightweight async probe that also detects permission newly granted while the app is running
    /// (since `CGPreflightScreenCaptureAccess` can occasionally lag behind on macOS 15+).
    func probeScreenRecordingAuthorized() async -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return !content.displays.isEmpty
        } catch {
            return false
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Reveals the running `.app` bundle in Finder so the user can easily locate or drag it into System Settings.
    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}
