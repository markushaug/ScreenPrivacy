import AppKit
import SwiftUI

struct SettingsView: View {
    @StateObject private var model: SettingsModel
    @ObservedObject private var updater = UpdateChecker.shared

    init(initialTab: ControlPanelTab = .redact, demoMode: Bool = false) {
        _model = StateObject(wrappedValue: SettingsModel(initialTab: initialTab, demoMode: demoMode))
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer().frame(height: 28)

            headerBar
                .padding(.horizontal, 22)
                .padding(.bottom, 12)

            tabBar
                .padding(.horizontal, 22)
                .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let update = updater.availableUpdate, !updater.isBannerDismissed {
                        updateAvailableBanner(update)
                    }

                    if model.needsPermissions {
                        permissionsNotice
                    }

                    switch model.selectedTab {
                    case .redact:
                        RedactTabView(model: model)
                    case .apps:
                        AppsTabView(model: model)
                    case .browser:
                        BrowserTabView(model: model)
                    case .profiles:
                        ProfilesTabView(model: model)
                    case .settings:
                        SettingsTabView(model: model, updater: updater)
                    }
                }
                .padding(22)
            }

            Divider()

            footerBar
                .padding(.horizontal, 22)
                .padding(.vertical, 11)
        }
        .frame(minWidth: 540, idealWidth: 580, minHeight: 560, idealHeight: 620)
        .background(Color(NSColor.windowBackgroundColor))
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: model.selectedTab) { _, tab in
            if tab == .apps {
                model.refreshRunningApps()
            }
        }
        .sheet(isPresented: $model.showBrowserInstallSheet) {
            browserExtensionSheet
        }
        .sheet(isPresented: $model.showAboutSheet) {
            aboutSheet
        }
    }

    // MARK: - Header & Tab Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            if let logo = model.appLogo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("ScreenPrivacy")
                    .font(.system(size: 15.5, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isProtectionActive ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 6.5, height: 6.5)
                    Text(model.isProtectionActive ? "Active · ⌘⇧P" : "Paused · ⌘⇧P")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Menu {
                ForEach(model.profiles) { profile in
                    Button {
                        model.selectProfile(profile)
                    } label: {
                        if profile.id == model.activeProfileID {
                            Label(profile.name, systemImage: "checkmark")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
                Divider()
                Button("Manage Profiles…") {
                    model.selectedTab = .profiles
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 10.5, weight: .medium))
                    Text(model.activeProfileName)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .opacity(0.6)
                }
                .foregroundStyle(.primary.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.055))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()

            Button {
                model.showBrowserInstallSheet = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.isBrowserConnected ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 6, height: 6)
                    Text(model.isBrowserConnected ? "Synced" : "Chrome")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.05))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
                )
            }
            .buttonStyle(.plain)
            .help(model.isBrowserConnected ? "Chrome extension synced" : "Set up Chrome extension")

            Toggle("", isOn: Binding(
                get: { model.isProtectionActive },
                set: { _ in model.toggleProtection() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("Enable ScreenPrivacy")
        }
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(ControlPanelTab.allCases) { tab in
                let isSelected = (model.selectedTab == tab)
                Button {
                    model.selectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                        Text(tab.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        if tab == .apps, let badge = model.appsTabBadgeText {
                            Text(badge)
                                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule()
                                        .fill(isSelected ? Color.primary.opacity(0.12) : Color.primary.opacity(0.08))
                                )
                        }
                        if tab == .browser && model.isBrowserConnected {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6.5)
                    .padding(.horizontal, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color(NSColor.controlBackgroundColor) : Color.clear)
                            .shadow(color: isSelected ? Color.black.opacity(0.07) : Color.clear, radius: 1.5, y: 0.5)
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(isSelected ? Color.primary.opacity(0.08) : Color.clear, lineWidth: 0.5)
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    // MARK: - Update & Permission Banners

    private func updateAvailableBanner(_ update: AppUpdateInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("ScreenPrivacy v\(update.version) is available")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("Signed & verified via GitHub Releases (current: v\(updater.currentVersion)).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Notes") {
                NSWorkspace.shared.open(update.releaseURL)
            }
            .controlSize(.small)

            Button("Install & Relaunch") {
                updater.downloadAndInstall(update)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)

            Button {
                updater.isBannerDismissed = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss update banner")
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
                )
        )
    }

    private var permissionsNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Allow access so ScreenPrivacy can hide text, URL bars, and images across your apps.")
                .font(.system(size: 12.5, weight: .medium))

            HStack(spacing: 8) {
                if !model.isScreenRecordingAuthorized {
                    Button(model.isRequestingScreenRecording ? "Opening…" : "Allow Screen Access") {
                        model.requestScreenCapture()
                    }
                    .controlSize(.small)
                }
                if !model.isAccessibilityTrusted {
                    Button("Allow App Access") {
                        model.requestAccessibility()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .quietSectionSurface()
    }

    // MARK: - Chrome Extension Setup Sheet

    private var browserExtensionSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Chrome Extension Setup")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isBrowserConnected ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(model.isBrowserConnected ? "Paired & Synced" : "Waiting for Pairing")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.isBrowserConnected ? .primary : .secondary)
                }
            }

            Text("Syncs your saved profiles, hidden words, custom regexes, and native tab hiding directly into Chrome, Brave, Arc, or Edge for zero-lag webpage scrolling.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)

            if let storeURL = SettingsModel.publishedChromeWebStoreURL {
                Button {
                    NSWorkspace.shared.open(storeURL)
                } label: {
                    HStack {
                        Image(systemName: "safari")
                        Text("Install from Chrome Web Store")
                            .fontWeight(.medium)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                    }
                    .padding(12)
                }
                .buttonStyle(.borderedProminent)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text("Quick Install & Pair")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    stepBadge("1")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open Extensions Page & Turn On \"Developer mode\"")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Copies chrome://extensions and switches to your browser — paste with ⌘L then ⌘V.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.copiedExtensionsURL ? "Copied ✓" : "Copy & Open Browser") {
                        model.copyURLAndFocusBrowser()
                    }
                    .controlSize(.small)
                }

                Divider().opacity(0.6)

                HStack(spacing: 10) {
                    stepBadge("2")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Drag BrowserExtension Onto Chrome")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Or click \"Load unpacked\" in Chrome and pick BrowserExtension.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 10) {
                    HStack(spacing: 9) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.primary.opacity(0.75))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("BrowserExtension")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("Drag me directly onto chrome://extensions")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "hand.draw")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                            )
                    )
                    .onDrag {
                        NSItemProvider(object: model.browserExtensionFolderURL as NSURL)
                    }

                    Button("Show in Finder") {
                        model.revealBrowserExtensionInFinder()
                    }
                    .controlSize(.regular)
                }

                Divider().opacity(0.6)

                HStack(spacing: 10) {
                    stepBadge("3")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Copy Pairing Token Into Extension Popup")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Authenticates local sync so websites can never read your hidden words.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(model.copiedPairingToken ? "Copied ✓" : "Copy Token") {
                        model.copyBridgePairingToken()
                    }
                    .controlSize(.small)
                }
            }
            .padding(14)
            .quietSectionSurface()

            HStack {
                Spacer()
                Button("Done") {
                    model.showBrowserInstallSheet = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 500)
    }

    private func stepBadge(_ num: String) -> some View {
        Text(num)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .frame(width: 20, height: 20)
            .background(Color.primary.opacity(0.10), in: Circle())
    }

    // MARK: - About Sheet

    private var aboutSheet: some View {
        VStack(spacing: 14) {
            if let logo = model.appLogo {
                Image(nsImage: logo)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 64, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    )
            }

            VStack(spacing: 3) {
                Text("ScreenPrivacy")
                    .font(.system(size: 18, weight: .semibold))
                Text("Version \(model.appVersion)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Text("Real-time screen & browser redaction for macOS.\n100% on-device — zero cloud, zero telemetry, nothing ever leaves your Mac.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.horizontal, 12)

            HStack(spacing: 4) {
                Text("© Markus Haug ·")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let siteURL = URL(string: "https://haugmarkus.com") {
                    Link("haugmarkus.com", destination: siteURL)
                        .font(.system(size: 12, weight: .medium))
                }
                Text("·")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let repoURL = URL(string: "https://github.com/markushaug/ScreenPrivacy") {
                    Link("GitHub", destination: repoURL)
                        .font(.system(size: 12, weight: .medium))
                }
            }

            Divider()
                .padding(.vertical, 2)

            HStack(spacing: 8) {
                Button("Chrome Extension…") {
                    model.showAboutSheet = false
                    model.showBrowserInstallSheet = true
                }
                .controlSize(.small)

                Button("Check for Updates") {
                    model.showAboutSheet = false
                    model.selectedTab = .settings
                    updater.checkForUpdates(userInitiated: true)
                }
                .controlSize(.small)

                Spacer()

                Button("Close") {
                    model.showAboutSheet = false
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
            }
        }
        .padding(24)
        .frame(width: 390)
    }

    // MARK: - Quiet Footer & Stats Popover

    private var footerBar: some View {
        HStack(spacing: 14) {
            Text("\(model.activeProfileName) · \(model.activeAppFilterSummary)")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()

            Button {
                model.showAboutSheet = true
            } label: {
                Text("About")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Button {
                model.showNerdStats.toggle()
            } label: {
                Text("Stats for Nerds")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $model.showNerdStats, arrowEdge: .top) {
                nerdStatsPopover
            }
        }
    }

    private var nerdStatsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Stats for Nerds")
                .font(.system(size: 12.5, weight: .semibold))

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                nerdRow("Active blurs", "\(model.telemetry.activePatches) (AX \(model.telemetry.axPatchCount) · OCR \(model.telemetry.ocrPatchCount) · Pinned \(model.telemetry.customAreaCount))")
                nerdRow("App scope", model.activeAppFilterSummary)
                nerdRow("Browser bridge", model.isBrowserConnected ? "Paired (127.0.0.1:49381)" : "Unpaired")
                nerdRow("Screen stream", model.telemetry.isStreamingOCR ? "Running" : "Off")
                nerdRow("Vision pass", model.telemetry.lastOCRMs > 0 ? "\(Int(model.telemetry.lastOCRMs)) ms" : "—")
                nerdRow("Tracking rate", "\(model.telemetry.targetFPS) Hz")
                nerdRow("Permissions", "Screen \(model.isScreenRecordingAuthorized ? "✓" : "✕") · App \(model.isAccessibilityTrusted ? "✓" : "✕")")
            }

            if !model.telemetry.protectedApps.isEmpty {
                let summary = model.telemetry.protectedApps
                    .map { "\($0.appName) (\($0.count))" }
                    .joined(separator: ", ")
                Text("Windows: \(summary)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Divider()

            HStack(spacing: 6) {
                Button("Test Blur") { model.requestTestBlur() }
                    .controlSize(.small)

                Button("Rescan") { model.requestRescan() }
                    .controlSize(.small)

                Button("Show in Finder") { model.revealAppInFinder() }
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private func nerdRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
        }
    }
}

// MARK: - Shared Section Title, Quiet Surface & Flow Layout

struct SettingsSectionTitle: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

struct QuietSectionSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(NSColor.controlBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                    )
            )
    }
}

extension View {
    func quietSectionSurface() -> some View {
        modifier(QuietSectionSurface())
    }
}

struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 440
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = 0

        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > maxW && x > 0 {
                x = 0
                y += rowH + spacing
                rowH = 0
            }
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowH: CGFloat = 0

        for sub in subviews {
            let size = sub.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX && x > bounds.minX {
                x = bounds.minX
                y += rowH + spacing
                rowH = 0
            }
            sub.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
    }
}
