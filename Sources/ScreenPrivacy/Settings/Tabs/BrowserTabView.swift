import SwiftUI

struct BrowserTabView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionTitle("Chrome / Brave / Arc / Edge Extension")

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(model.isBrowserConnected ? Color.green : Color.secondary.opacity(0.45))
                            .frame(width: 9, height: 9)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.isBrowserConnected ? "Extension Paired & Synced" : "Extension Not Connected")
                                .font(.system(size: 13, weight: .semibold))
                            Text(
                                model.isBrowserConnected
                                    ? "Authenticated over 127.0.0.1:49381 for zero-lag webpage scrolling and native tab hiding."
                                    : "Install the companion extension and paste your Pairing Token below to sync securely."
                            )
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button(model.isBrowserConnected ? "Setup…" : "Install Extension…") {
                            model.showBrowserInstallSheet = true
                        }
                        .controlSize(.small)
                    }

                    Divider().opacity(0.6)

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Bridge Pairing Token")
                                .font(.system(size: 12, weight: .medium))
                            Text(model.maskedPairingTokenPreview)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button(model.copiedPairingToken ? "Copied ✓" : "Copy Token") {
                            model.copyBridgePairingToken()
                        }
                        .controlSize(.small)

                        Button("Regenerate") {
                            model.regenerateBridgePairingToken()
                        }
                        .controlSize(.small)
                        .help("Generate a new 256-bit token and disconnect previously paired extensions")
                    }
                }
                .padding(14)
                .quietSectionSurface()
            }

            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionTitle("Tabs & URL Bar")

                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("Hide browser URL bar", isOn: $model.hideBrowserAddressBar)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13))
                            .onChange(of: model.hideBrowserAddressBar) { _, _ in model.commitHideBrowserAddressBar() }
                        Text("Locks cleanly onto the browser’s address bar across Chrome, Brave, Arc, Edge, Safari, and Firefox.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }

                    Divider().opacity(0.6)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 24) {
                            Toggle("Hide browser tab names", isOn: $model.hideBrowserTabNames)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 13))
                                .onChange(of: model.hideBrowserTabNames) { _, _ in model.commitHideBrowserTabNames() }

                            Toggle("Hide browser tab icons", isOn: $model.hideBrowserTabIcons)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 13))
                                .onChange(of: model.hideBrowserTabIcons) { _, _ in model.commitHideBrowserTabIcons() }
                        }

                        Text("Replaces all open tab titles with •••• and site favicons with a neutral dot natively inside the Chrome extension.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .quietSectionSurface()
            }

            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionTitle("Extension Shortcuts")

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), alignment: .leading),
                        GridItem(.flexible(), alignment: .leading)
                    ],
                    spacing: 10
                ) {
                    shortcutRow("⌥⇧P", "Pause or resume")
                    shortcutRow("⌥⇧T", "Toggle tab names")
                    shortcutRow("⌥⇧B", "Draw scrolling blur box")
                    shortcutRow("⌥⇧C", "Click element to blur")
                }
                .padding(14)
                .quietSectionSurface()
            }
        }
    }

    private func shortcutRow(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 8) {
            Text(keys)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.08))
                )
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }
}
