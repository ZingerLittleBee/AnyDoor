import PluginInterface
import PluginSupport
import SwiftUI

struct LaunchdQuickCreateView: View {
    @Environment(\.pluginHostContext) private var host
    @Bindable var store: LaunchdStore
    @FocusState private var isNLInputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            LaunchdDivider()
            splitContent
            LaunchdDivider()
            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            isNLInputFocused = true
            store.rebuildQuickCreateDraft()
        }
        .onChange(of: store.quickCreateInput) { _, _ in
            store.rebuildQuickCreateDraft()
        }
        .onChange(of: store.quickCreateDomain) { _, _ in
            store.rebuildQuickCreateDraft()
        }
        .onChange(of: store.quickCreateCustomLabel) { _, _ in
            store.rebuildQuickCreateDraft()
        }
        .onChange(of: store.quickCreateCustomName) { _, _ in
            store.rebuildQuickCreateDraft()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    store.returnToBrowse()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        LocalizedText(.detailBackToList)
                            .font(.system(size: 12, weight: .medium))
                        LaunchdKeyCap("Esc")
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)

                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    LocalizedText(.quickCreateTitle)
                        .font(.system(size: 14, weight: .semibold))
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.accentColor)
                TextField(L(host, .quickCreateInputPlaceholder), text: $store.quickCreateInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($isNLInputFocused)
                if !store.quickCreateInput.isEmpty {
                    Button {
                        store.quickCreateInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.75)
            )

            HStack(spacing: 6) {
                LocalizedText(.quickCreateExamplesLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                exampleChip(.quickCreateExample1)
                exampleChip(.quickCreateExample2)
                exampleChip(.quickCreateExample3)
                Spacer()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func exampleChip(_ key: L10n.Key) -> some View {
        let text = L(host, key)
        return Button {
            store.quickCreateInput = text
        } label: {
            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
        }
        .buttonStyle(.plain)
    }

    private var splitContent: some View {
        HStack(spacing: 0) {
            leftColumn
                .frame(width: 420)
            LaunchdVerticalDivider()
            rightColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var leftColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let draft = store.quickCreateDraft {
                    VStack(alignment: .leading, spacing: 6) {
                        LocalizedText(.quickCreateParsedTriggers)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            triggerBadge(symbol: "clock", text: draft.scheduleSummary, tint: .blue)
                            if draft.runAtLoad {
                                triggerBadge(symbol: "bolt.fill", text: L(host, .quickCreateRunAtLoad), tint: .green)
                            }
                            if draft.keepAlive {
                                triggerBadge(symbol: "infinity", text: L(host, .quickCreateKeepAlive), tint: .orange)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    LocalizedText(.quickCreateTargetDomain)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        domainOptionButton(domain: .userAgent, titleKey: .quickCreateDomainUser, symbol: "person.fill")
                        domainOptionButton(domain: .systemDaemon, titleKey: .quickCreateDomainDaemon, symbol: "key.fill")
                    }
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        LocalizedText(.quickCreateDisplayName)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        TextField(
                            store.quickCreateDraft?.displayName ?? "My Task",
                            text: $store.quickCreateCustomName
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.055))
                        )
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        LocalizedText(.quickCreateServiceLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        TextField(
                            store.quickCreateDraft?.label ?? "dev.user.task",
                            text: $store.quickCreateCustomLabel
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.055))
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    LocalizedText(.quickCreateTemplates)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        ForEach(LaunchdNaturalLanguageParser.templates, id: \.id) { template in
                            QuickCreateTemplateCard(
                                template: template,
                                host: host,
                                onTap: { store.applyQuickCreateTemplate(template) }
                            )
                        }
                    }
                }

                if let draft = store.quickCreateDraft {
                    VStack(alignment: .leading, spacing: 5) {
                        LocalizedText(.quickCreateCommandPreview)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(LaunchdCommandBuilder.bootstrapCommand(for: draft))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.primary.opacity(0.045))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                            )
                    }
                }
            }
            .padding(14)
            .launchdOverlayScrollers()
        }
    }

    private func triggerBadge(symbol: String, text: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(0.14))
        )
    }

    private func domainOptionButton(domain: LaunchdDomain, titleKey: L10n.Key, symbol: String) -> some View {
        let selected = store.quickCreateDomain == domain
        return Button {
            store.quickCreateDomain = domain
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                LocalizedText(titleKey)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.accentColor : .secondary)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.07), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var rightColumn: some View {
        let xml = store.quickCreateDraft?.plistXML ?? ""
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                LocalizedText(.quickCreateGeneratedXml)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if store.isValidatingQuickCreate {
                    ProgressView()
                        .controlSize(.mini)
                } else if let lint = store.quickCreateLintResult {
                    HStack(spacing: 4) {
                        Image(systemName: lint.isValid ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(lint.isValid ? .green : .red)
                        LocalizedText(lint.isValid ? .detailLintValid : .detailLintInvalid)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(lint.isValid ? .green : .red)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill((lint.isValid ? Color.green : Color.red).opacity(0.13)))
                }

                if !xml.isEmpty {
                    Button {
                        store.copyToClipboard(xml)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 10))
                            LocalizedText(.detailCopyXml)
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if let lint = store.quickCreateLintResult, !lint.isValid, !lint.errors.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lint.errors, id: \.self) { err in
                        Text(err)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.09))
            }

            LaunchdDivider()

            PlainTextEditor(
                text: .constant(xml),
                isEditable: false
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footerBar: some View {
        let canSubmit = store.quickCreateDraft != nil
            && (store.quickCreateLintResult?.isValid ?? true)
            && !store.isCreatingJob
        return HStack(spacing: 10) {
            if let path = store.quickCreateDraft?.plistPath {
                Text(path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                store.returnToBrowse()
            } label: {
                HStack(spacing: 5) {
                    LocalizedText(.quickCreateCancel)
                        .font(.system(size: 12, weight: .medium))
                    LaunchdKeyCap("Esc")
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
            }
            .buttonStyle(.plain)

            Button {
                store.submitQuickCreate()
            } label: {
                HStack(spacing: 6) {
                    if store.isCreatingJob {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    LocalizedText(.quickCreateSubmit)
                        .font(.system(size: 12, weight: .semibold))
                    LaunchdKeyCap("⌘↵", lit: canSubmit)
                }
                .foregroundStyle(canSubmit ? .white : .secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5.5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(canSubmit ? Color.accentColor : Color.primary.opacity(0.08))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct QuickCreateTemplateCard: View {
    let template: LaunchdTemplate
    let host: PluginHostContext?
    let onTap: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 7) {
                Image(systemName: template.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(resolvedTitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(resolvedSubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.08) : Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHoverSafe { isHovered = $0 }
    }

    private var resolvedTitle: String {
        if let localized = host?.localizedString(template.titleKey), localized != template.titleKey {
            return localized
        }
        return template.id
    }

    private var resolvedSubtitle: String {
        if let localized = host?.localizedString(template.subtitleKey), localized != template.subtitleKey {
            return localized
        }
        let isZh = host?.effectiveLocale.identifier.lowercased().hasPrefix("zh") ?? false
        return isZh ? template.sampleInputZh : template.sampleInputEn
    }
}
