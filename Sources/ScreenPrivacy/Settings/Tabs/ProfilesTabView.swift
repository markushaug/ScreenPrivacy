import AppKit
import SwiftUI

struct ProfilesTabView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SettingsSectionTitle("Saved Profiles")
                Spacer()
                Button {
                    model.renamingProfileID = nil
                    model.isCreatingProfile.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("New Profile")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .controlSize(.small)
            }

            if model.isCreatingProfile {
                HStack(spacing: 8) {
                    TextField("Profile name (e.g. Client Demo, Streaming, Chrome Only)…", text: $model.newProfileName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .onSubmit { model.createNewProfile() }

                    Button("Create") { model.createNewProfile() }
                        .controlSize(.small)

                    Button("Cancel") {
                        model.isCreatingProfile = false
                        model.newProfileName = ""
                    }
                    .controlSize(.small)
                }
                .padding(12)
                .quietSectionSurface()
            }

            VStack(spacing: 8) {
                ForEach(model.profiles) { profile in
                    let isSelected = (profile.id == model.activeProfileID)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.5))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                                Text(model.profileSummary(profile))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Menu {
                                Button("Rename…") { model.beginRename(profile) }
                                Button("Duplicate") { model.duplicateProfile(profile) }
                                if model.profiles.count > 1 {
                                    Divider()
                                    Button("Delete", role: .destructive) { model.deleteProfile(profile) }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                        }

                        if model.renamingProfileID == profile.id {
                            HStack(spacing: 8) {
                                TextField("Profile name", text: $model.renameText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                    .onSubmit { model.commitRename() }
                                Button("Save") { model.commitRename() }
                                    .controlSize(.small)
                                Button("Cancel") { model.renamingProfileID = nil }
                                    .controlSize(.small)
                            }
                        }
                    }
                    .padding(12)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(NSColor.controlBackgroundColor))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.07),
                                        lineWidth: isSelected ? 1.25 : 1
                                    )
                            )
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        model.selectProfile(profile)
                    }
                }
            }

            Text("Every change across Redact, Apps, Browser, and Settings saves automatically to \"\(model.activeProfileName)\".")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
        }
    }
}
