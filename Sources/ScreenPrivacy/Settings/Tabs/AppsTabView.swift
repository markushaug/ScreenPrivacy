import AppKit
import SwiftUI

struct AppsTabView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                SettingsSectionTitle("Protection Scope")

                VStack(alignment: .leading, spacing: 11) {
                    Picker("Protection Scope", selection: $model.appFilterMode) {
                        ForEach(AppFilterMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: model.appFilterMode) { _, _ in model.commitAppFilterMode() }

                    Text(scopeDescription)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .quietSectionSurface()
            }

            if model.appFilterMode == .browsersOnly {
                browsersOnlyInfoCard
            } else {
                appFilterListCard
                runningAppsPickerCard
            }
        }
    }

    private var scopeDescription: String {
        switch model.appFilterMode {
        case .allExceptExcluded:
            return "Protects every macOS app and browser except apps you exclude below."
        case .browsersOnly:
            return "Protects web browsers only (Chrome, Brave, Arc, Edge, Safari, Firefox). All other macOS apps stay untouched."
        case .onlyIncluded:
            return "Only protects the apps you add below. All other macOS apps and browsers are ignored."
        }
    }

    private var browsersOnlyInfoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .font(.system(size: 20))
                    .foregroundStyle(.primary.opacity(0.75))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Browser-Only Protection Active")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Saved to profile \"\(model.activeProfileName)\". Native macOS apps like Xcode, Terminal, Notes, and Finder are completely skipped.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }

            Divider().opacity(0.6)

            HStack {
                Text("Supported: Chrome, Brave, Arc, Edge, Safari, Firefox, Vivaldi, Opera, Zen, Orion")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Browser Options →") {
                    model.selectedTab = .browser
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .quietSectionSurface()
    }

    private var appFilterListCard: some View {
        let isInclude = (model.appFilterMode == .onlyIncluded)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SettingsSectionTitle(isInclude ? "Included Apps" : "Excluded Apps")
                Spacer()
                if !model.activeAppList.isEmpty {
                    Button("Clear") {
                        model.clearActiveAppList()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    TextField(
                        isInclude ? "Add app name (e.g. Google Chrome, Slack)…" : "Exclude app name (e.g. Notes, Spotify)…",
                        text: $model.newAppNameInput
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .onSubmit { model.addAppFromInput() }

                    if !model.newAppNameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Add") { model.addAppFromInput() }
                            .controlSize(.small)
                    }

                    Button("Choose App…") {
                        model.pickApplicationsFromPanel()
                    }
                    .controlSize(.small)

                    if isInclude {
                        Button("+ Browsers") {
                            model.addCommonBrowsersToIncluded()
                        }
                        .controlSize(.small)
                        .help("Add installed browsers to the include list")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(NSColor.textBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                )

                if model.activeAppList.isEmpty {
                    Text(
                        isInclude
                            ? "No apps selected yet — click any open app below or use Choose App… to start protecting specific apps."
                            : "No apps excluded — ScreenPrivacy is currently protecting every app on your Mac."
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
                } else {
                    ChipFlowLayout(spacing: 7) {
                        ForEach(model.activeAppList, id: \.self) { appName in
                            HStack(spacing: 6) {
                                if let icon = model.icon(forAppNamed: appName) {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 15, height: 15)
                                }
                                Text(appName)
                                    .font(.system(size: 12.5))
                                Button {
                                    model.removeAppFromActiveList(appName)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 15, height: 15)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(appName)")
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 6)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.055))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                                    )
                            )
                        }
                    }
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var runningAppsPickerCard: some View {
        let isInclude = (model.appFilterMode == .onlyIncluded)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                SettingsSectionTitle("Open Apps (Click to \(isInclude ? "Include" : "Exclude"))")
                Spacer()
                Button {
                    model.refreshRunningApps()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10))
                        Text("Refresh")
                            .font(.system(size: 11.5))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            if model.runningApps.isEmpty {
                Text("No other running applications detected.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .quietSectionSurface()
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 8
                ) {
                    ForEach(model.runningApps) { app in
                        let selected = model.isAppInActiveList(app.name)
                        Button {
                            model.toggleAppInActiveList(app.name)
                        } label: {
                            HStack(spacing: 8) {
                                if let icon = app.icon {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 18, height: 18)
                                } else {
                                    Image(systemName: "app")
                                        .frame(width: 18, height: 18)
                                }
                                Text(app.name)
                                    .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: selected ? (isInclude ? "checkmark.circle.fill" : "minus.circle.fill") : "plus.circle")
                                    .font(.system(size: 13))
                                    .foregroundStyle(selected ? (isInclude ? Color.green : Color.orange) : Color.secondary.opacity(0.6))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(selected ? Color.primary.opacity(0.08) : Color.primary.opacity(0.03))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(selected ? 0.16 : 0.06), lineWidth: 0.75)
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .quietSectionSurface()
            }
        }
    }
}
