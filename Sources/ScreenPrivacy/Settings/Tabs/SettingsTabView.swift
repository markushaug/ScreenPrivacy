import AppKit
import SwiftUI

struct SettingsTabView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var updater: UpdateChecker

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            appearanceCard
            customRegexCard
            behaviorCard
            updatesCard
        }
    }

    private var appearanceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Appearance")

            VStack(alignment: .leading, spacing: 12) {
                Picker("Style", selection: $model.blurStyle) {
                    ForEach(BlurStyle.allCases, id: \.self) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: model.blurStyle) { _, _ in model.commitStyle() }

                if model.blurStyle != .bar {
                    HStack(spacing: 12) {
                        Text("Strength")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        Slider(value: $model.blurIntensity, in: 6...50, step: 1)
                            .controlSize(.small)
                            .onChange(of: model.blurIntensity) { _, _ in model.commitIntensity() }
                    }
                }

                Toggle("Hold pointer on blur to peek", isOn: $model.hoverRevealEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13))
                    .onChange(of: model.hoverRevealEnabled) { _, _ in model.commitHoverReveal() }

                if model.hoverRevealEnabled {
                    HStack(spacing: 10) {
                        Text("Peek delay")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                        Slider(value: $model.hoverRevealDelay, in: 0.15...1.50, step: 0.05)
                            .controlSize(.small)
                            .onChange(of: model.hoverRevealDelay) { _, _ in model.commitHoverReveal() }
                        Text(String(format: "%.2fs", model.hoverRevealDelay))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var customRegexCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Custom Regular Expressions")

            VStack(alignment: .leading, spacing: 8) {
                Text("Match custom IDs, customer numbers, or internal tokens across macOS apps and Chrome.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("Label (optional)", text: $model.newRegexName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .frame(width: 135)

                    TextField("Pattern, e.g. ORD-\\d{4,}", text: $model.newRegexPattern)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .onSubmit { model.addCustomRegex() }

                    Button("Add") {
                        model.addCustomRegex()
                    }
                    .controlSize(.regular)
                    .disabled(!model.canAddRegex)
                }

                HStack(spacing: 12) {
                    Toggle("Ignore case", isOn: $model.newRegexIgnoreCase)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    if let err = model.newRegexValidationError {
                        Text(err)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                    }
                    Spacer()
                }

                if !model.newRegexPattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && model.newRegexValidationError == nil {
                    HStack(spacing: 8) {
                        TextField("Test sample text…", text: $model.regexSampleTest)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))

                        if !model.regexSampleTest.isEmpty {
                            let hits = model.liveRegexPreviewMatches
                            Text(hits.isEmpty ? "No match" : "Matches: \(hits.prefix(3).joined(separator: ", "))")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(hits.isEmpty ? Color.secondary : Color.green)
                                .lineLimit(1)
                        }
                    }
                }

                if !model.customRegexes.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(model.customRegexes) { rule in
                            HStack(spacing: 8) {
                                Toggle("", isOn: Binding(
                                    get: { rule.isEnabled },
                                    set: { model.toggleCustomRegex(rule, enabled: $0) }
                                ))
                                .toggleStyle(.checkbox)
                                .labelsHidden()

                                if !rule.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(rule.name)
                                        .font(.system(size: 12.5, weight: .medium))
                                }

                                Text("/\(rule.pattern)/\(rule.isCaseInsensitive ? "i" : "")")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                Spacer()

                                Button {
                                    model.removeCustomRegex(rule)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 18, height: 18)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.04))
                            )
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var behaviorCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Behavior")

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Match hidden words inside domains & compound words", isOn: $model.matchInsideWords)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                    .onChange(of: model.matchInsideWords) { _, _ in model.commitMatchInsideWords() }

                Toggle("Visible in screen shares & screenshots", isOn: $model.includeInScreenShare)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                    .onChange(of: model.includeInScreenShare) { _, _ in model.commitIncludeInScreenShare() }

                Toggle("Start ScreenPrivacy at login", isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 12.5))
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .quietSectionSurface()
        }
    }

    private var updatesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Updates (GitHub Releases)")

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version \(model.appVersion)")
                            .font(.system(size: 13, weight: .semibold))
                        Text(updateStatusText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(updateStatusIsError ? Color.red : Color.secondary)
                    }

                    Spacer()

                    switch updater.state {
                    case .checking, .verifying, .installing:
                        ProgressView()
                            .controlSize(.small)
                    case .downloading(let progress):
                        HStack(spacing: 8) {
                            ProgressView(value: progress)
                                .frame(width: 90)
                                .controlSize(.small)
                            Text("\(Int(progress * 100))%")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    case .available(let update):
                        HStack(spacing: 6) {
                            Button("Release Notes") {
                                NSWorkspace.shared.open(update.releaseURL)
                            }
                            .controlSize(.small)
                            Button("Install v\(update.version)") {
                                updater.downloadAndInstall(update)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                    default:
                        Button("Check for Updates") {
                            updater.checkForUpdates(userInitiated: true)
                        }
                        .controlSize(.small)
                    }
                }

                Divider().opacity(0.6)

                Toggle("Automatically check GitHub Releases for updates", isOn: $model.checkForUpdatesAutomatically)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                    .onChange(of: model.checkForUpdatesAutomatically) { _, _ in
                        model.commitCheckForUpdatesAutomatically()
                    }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var updateStatusText: String {
        switch updater.state {
        case .idle:
            if let last = updater.lastCheckedAt {
                let fmt = RelativeDateTimeFormatter()
                fmt.unitsStyle = .short
                return "Last checked \(fmt.localizedString(for: last, relativeTo: Date())) · verifies SHA-256 & Apple signature"
            }
            return "Checks GitHub Releases (no telemetry) · verifies SHA-256 & Apple signature"
        case .checking:
            return "Checking GitHub Releases…"
        case .upToDate(let v):
            return "You’re up to date (v\(v))."
        case .available(let info):
            return "Update v\(info.version) ready to install."
        case .downloading:
            return "Downloading signed DMG from GitHub…"
        case .verifying:
            return "Verifying SHA-256 checksum and Apple code signature…"
        case .installing:
            return "Installing update and relaunching…"
        case .error(let msg):
            return msg
        }
    }

    private var updateStatusIsError: Bool {
        if case .error = updater.state { return true }
        return false
    }
}
