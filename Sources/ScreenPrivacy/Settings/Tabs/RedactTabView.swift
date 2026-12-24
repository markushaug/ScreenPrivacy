import AppKit
import SwiftUI

struct RedactTabView: View {
    @ObservedObject var model: SettingsModel

    private let primaryCategories: [SensitiveCategory] = [
        .email, .secret,
        .phone, .currency,
        .creditCard, .iban,
        .address, .ipAddress
    ]

    private let extraCategories: [SensitiveCategory] = [
        .url, .ssn,
        .personName, .organization,
        .place
    ]

    private var activeExtraCount: Int {
        extraCategories.filter { model.enabled.contains($0) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            wordsSection
            imagesAndAreasSection
            autoHideSection
        }
    }

    private var wordsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Words to Hide")

            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    TextField("Add name, email, client, or word…", text: $model.newTermInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .onSubmit { model.addTermsFromInput() }

                    if !model.newTermInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Add") { model.addTermsFromInput() }
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(NSColor.textBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                        )
                )

                if model.terms.isEmpty {
                    Text("Type any word, name, or project above and press Return.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    ChipFlowLayout(spacing: 7) {
                        ForEach(model.terms, id: \.self) { term in
                            HStack(spacing: 6) {
                                Text(term)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.primary)
                                Button {
                                    model.removeTerm(term)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 15, height: 15)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(term)")
                            }
                            .padding(.leading, 10)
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

    private var imagesAndAreasSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Images & Screen Areas")

            VStack(alignment: .leading, spacing: 11) {
                Toggle("Text inside images, PDFs & screenshots", isOn: $model.textInImagesEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 13))
                    .onChange(of: model.textInImagesEnabled) { _, _ in model.commitTextInImages() }

                HStack(spacing: 24) {
                    Toggle("Faces in photos & videos", isOn: model.binding(for: .face))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13))

                    Toggle("QR codes & barcodes", isOn: model.binding(for: .qrCode))
                        .toggleStyle(.checkbox)
                        .font(.system(size: 13))
                }

                Divider()
                    .opacity(0.6)

                HStack(spacing: 10) {
                    Button {
                        model.requestSelectCustomArea()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.viewfinder")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("Blur Area on Screen")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                    }
                    .controlSize(.regular)

                    Text("⌘⇧B")
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.secondary)

                    Spacer()

                    if model.telemetry.customAreaCount > 0 {
                        Text("\(model.telemetry.customAreaCount) pinned")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Button("Clear") { model.requestClearCustomAreas() }
                            .controlSize(.small)
                    } else {
                        Text("Pin over any chart, photo, or widget")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }

    private var autoHideSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSectionTitle("Auto-Detect")

            VStack(alignment: .leading, spacing: 11) {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), alignment: .leading),
                        GridItem(.flexible(), alignment: .leading)
                    ],
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(primaryCategories, id: \.self) { category in
                        Toggle(category.displayName, isOn: model.binding(for: category))
                            .toggleStyle(.checkbox)
                            .font(.system(size: 13))
                    }
                }

                Divider()
                    .opacity(0.6)

                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        model.showMoreCategories.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: model.showMoreCategories ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .frame(width: 10)
                        Text(activeExtraCount > 0 ? "More (\(activeExtraCount) on)" : "More categories")
                            .font(.system(size: 12.5))
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if model.showMoreCategories {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), alignment: .leading),
                            GridItem(.flexible(), alignment: .leading)
                        ],
                        alignment: .leading,
                        spacing: 10
                    ) {
                        ForEach(extraCategories, id: \.self) { category in
                            Toggle(category.displayName, isOn: model.binding(for: category))
                                .toggleStyle(.checkbox)
                                .font(.system(size: 13))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(14)
            .quietSectionSurface()
        }
    }
}
