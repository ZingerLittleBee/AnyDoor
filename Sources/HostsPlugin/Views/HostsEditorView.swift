import PluginInterface
import PluginSupport
import SwiftUI

struct HostsEditorView: View {
    @Environment(\.pluginHostContext) private var host
    @Bindable var manager: HostsManager
    // A dedicated case for System Hosts instead of a nil UUID tag: List single
    // selection treats a nil tag as "no selection", which made the System Hosts
    // row impossible to select.
    private enum Selection: Hashable {
        case system
        case profile(UUID)
    }
    private enum Mode { case view, edit }

    @State private var selection: Selection? = .system
    @State private var mode: Mode = .view
    @State private var pendingEditProfileID: UUID?
    @State private var editorFocusRequestID: UUID?
    @State private var draftContent: String = ""
    @State private var draftSystemContent: String = ""
    @State private var originalSystemContent: String = ""
    @State private var renamingID: UUID?
    @State private var renameText: String = ""
    @FocusState private var focusedRenameID: UUID?
    @State private var showRestoreConfirm = false
    @State private var showDeleteConfirm = false
    @State private var applyingProfileIDs: Set<UUID> = []

    init(manager: HostsManager, initialProfileID: UUID? = nil) {
        self.manager = manager
        _selection = State(initialValue: initialProfileID.map(Selection.profile) ?? .system)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    Label {
                        LocalizedText(.hostsSystemTitle)
                    } icon: {
                        Image(systemName: "cpu")
                    }
                    .tag(Selection.system)
                }
                Section {
                    ForEach(manager.profiles) { profile in
                        profileRow(profile)
                            .tag(Selection.profile(profile.id))
                            .contextMenu {
                                ForEach(
                                    HostProfileContextMenuPolicy.actions(isActive: profile.isActive),
                                    id: \.self
                                ) { action in
                                    profileContextMenuItem(action, profile: profile)
                                }
                            }
                    }
                }
            }
            .frame(minWidth: 220)
            // Return toggles activation for the selected profile. Scoped to the
            // list's focus, so Return inside the content editor still inserts a
            // newline rather than toggling.
            .onKeyPress(.return) {
                guard renamingID == nil, let profile = selectedProfile else { return .ignored }
                guard !applyingProfileIDs.contains(profile.id) else { return .handled }
                toggleActive(profile)
                return .handled
            }
            // Delete / Backspace removes the selected profile.
            .onDeleteCommand { deleteSelected() }
            .toolbar {
                ToolbarItem {
                    Button { addProfile() } label: { Image(systemName: "plus") }
                }
            }
        } detail: {
            detail
        }
        .safeAreaInset(edge: .top) { HelperApprovalBanner() }
        .safeAreaInset(edge: .bottom) {
            if let error = manager.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .onAppear { loadDraft() }
        .onChange(of: manager.systemHosts) { _, _ in
            if mode == .view { loadDraft() }
        }
        .onChange(of: selection) { _, newSelection in
            if case let .profile(id) = newSelection, pendingEditProfileID == id {
                pendingEditProfileID = nil
                mode = .edit
            } else {
                pendingEditProfileID = nil
                mode = .view
            }
            editorFocusRequestID = nil
            loadDraft()
        }
        .onChange(of: focusedRenameID) { oldValue, newValue in
            if let oldValue, oldValue == renamingID, newValue != oldValue {
                commitRename(focusEditorIfEditing: false)
            }
        }
        .focusEffectDisabled()
    }

    @ViewBuilder
    private func profileRow(_ profile: HostProfile) -> some View {
        let isApplying = applyingProfileIDs.contains(profile.id)
        HStack {
            if isApplying {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: profile.isActive ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(profile.isActive ? .green : .secondary)
                    .onTapGesture { toggleActive(profile) }
                    .frame(width: 16, height: 16)
            }
            if renamingID == profile.id {
                TextField(L(host, .hostsFieldName), text: $renameText)
                    .textFieldStyle(.plain)
                    .focused($focusedRenameID, equals: profile.id)
                    .onSubmit { commitRename(focusEditorIfEditing: true) }
            } else {
                Text(profile.name)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func profileContextMenuItem(
        _ action: HostProfileContextAction,
        profile: HostProfile
    ) -> some View {
        Button(role: action.isDestructive ? .destructive : nil) {
            performContextAction(action, profile: profile)
        } label: {
            profileContextMenuLabel(action)
        }
        .disabled(action.togglesActivation && applyingProfileIDs.contains(profile.id))
    }

    private func performContextAction(_ action: HostProfileContextAction, profile: HostProfile) {
        switch action {
        case .enable, .disable: toggleActive(profile)
        case .rename: beginRename(profile)
        case .duplicate: duplicate(profile)
        case .delete: delete(profile)
        }
    }

    @ViewBuilder
    private func profileContextMenuLabel(_ action: HostProfileContextAction) -> some View {
        switch action {
        case .enable:
            Label { LocalizedText(.hostsProfileEnable) } icon: { Image(systemName: "checkmark.circle") }
        case .disable:
            Label { LocalizedText(.hostsProfileDisable) } icon: { Image(systemName: "circle") }
        case .rename:
            Label { LocalizedText(.hostsActionRename) } icon: { Image(systemName: "pencil") }
        case .duplicate:
            Label { LocalizedText(.hostsProfileDuplicate) } icon: { Image(systemName: "plus.square.on.square") }
        case .delete:
            Label { LocalizedText(.hostsActionDelete) } icon: { Image(systemName: "trash") }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let profile = selectedProfile {
            VStack(alignment: .leading, spacing: 8) {
                editorArea(text: $draftContent)
                HStack {
                    modeButton {
                        let name = consumePendingRename(for: profile)
                        await manager.updateProfile(profile, name: name, content: draftContent)
                    }
                    Spacer()
                    Button {
                        duplicate(profile)
                    } label: {
                        Label {
                            LocalizedText(.hostsProfileDuplicate)
                        } icon: {
                            Image(systemName: "plus.square.on.square")
                        }
                    }
                    Button(L(host, .hostsActionDelete), role: .destructive) { showDeleteConfirm = true }
                        .tint(.red)
                }
            }
            .padding()
            .confirmationDialog(L(host, .hostsDialogDeleteProfile, profile.name),
                                isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button(L(host, .hostsActionDelete), role: .destructive) { delete(profile) }
                Button(L(host, .hostsActionCancel), role: .cancel) {}
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                editorArea(text: $draftSystemContent)
                HStack {
                    modeButton {
                        await manager.updateSystemHosts(draftSystemContent, replacing: originalSystemContent)
                        draftSystemContent = manager.systemHosts
                        originalSystemContent = manager.systemHosts
                    }
                    Spacer()
                    Button(L(host, .hostsActionOpenDefaultEditor)) { HostsFileOpener.open() }
                    Button(L(host, .hostsActionRestoreFirstBackup)) { showRestoreConfirm = true }
                }
            }
            .padding()
            .confirmationDialog(L(host, .hostsDialogRestoreBackup),
                                isPresented: $showRestoreConfirm, titleVisibility: .visible) {
                Button(L(host, .hostsActionRestore), role: .destructive) { Task { await manager.restoreFirstRunBackup() } }
                Button(L(host, .hostsActionCancel), role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private func editorArea(text: Binding<String>) -> some View {
        PlainTextEditor(
            text: text,
            isEditable: mode == .edit,
            focusRequestID: editorFocusRequestID
        )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }

    @ViewBuilder
    private func modeButton(save: @escaping () async -> Void) -> some View {
        if mode == .edit {
            Button(L(host, .hostsActionSave)) {
                let savedSelection = selection
                Task {
                    await save()
                    if selection == savedSelection {
                        mode = .view
                        editorFocusRequestID = nil
                    }
                }
            }
            Button(L(host, .hostsActionCancel), role: .cancel) { cancelEditing() }
        } else {
            Button(L(host, .hostsActionEdit)) { beginEditing() }
        }
    }

    private func beginEditing() {
        mode = .edit
        editorFocusRequestID = UUID()
    }

    private func cancelEditing() {
        commitRename(focusEditorIfEditing: false)
        loadDraft()
        mode = .view
        editorFocusRequestID = nil
    }

    private var selectedProfile: HostProfile? {
        guard case let .profile(id) = selection else { return nil }
        return manager.profiles.first { $0.id == id }
    }

    private func loadDraft() {
        draftContent = selectedProfile?.content ?? ""
        if case .system = selection {
            draftSystemContent = manager.systemHosts
            originalSystemContent = manager.systemHosts
        }
    }

    private func addProfile() {
        commitRename(focusEditorIfEditing: false)
        guard let new = manager.createProfile(name: L(host, .hostsProfileNewName)) else { return }
        selectNewlyCreatedProfile(new)
    }

    private func selectNewlyCreatedProfile(_ profile: HostProfile) {
        pendingEditProfileID = profile.id
        selection = .profile(profile.id)
        mode = .edit
        editorFocusRequestID = nil
        draftContent = profile.content
        beginRename(profile)
    }

    private func beginRename(_ profile: HostProfile) {
        let id = profile.id
        renamingID = id
        renameText = profile.name
        Task { @MainActor in
            guard renamingID == id else { return }
            focusedRenameID = id
        }
    }

    private func consumePendingRename(for profile: HostProfile) -> String {
        guard renamingID == profile.id else { return profile.name }
        renamingID = nil
        focusedRenameID = nil
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? profile.name : name
    }

    private func commitRename(focusEditorIfEditing: Bool) {
        guard let id = renamingID,
              let profile = manager.profiles.first(where: { $0.id == id }) else { return }
        renamingID = nil
        if focusedRenameID == id {
            focusedRenameID = nil
        }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != profile.name {
            Task { await manager.updateProfile(profile, name: name, content: profile.content) }
        }
        if focusEditorIfEditing, mode == .edit, selection == .profile(id) {
            editorFocusRequestID = UUID()
        }
    }

    private func deleteSelected() {
        guard let profile = selectedProfile else { return }
        delete(profile)
    }

    private func duplicate(_ profile: HostProfile) {
        commitRename(focusEditorIfEditing: false)
        guard let duplicate = manager.duplicateProfile(profile) else { return }
        selectNewlyCreatedProfile(duplicate)
    }

    private func toggleActive(_ profile: HostProfile) {
        let id = profile.id
        guard !applyingProfileIDs.contains(id) else { return }
        let active = !profile.isActive
        applyingProfileIDs.insert(id)
        Task { @MainActor in
            defer { applyingProfileIDs.remove(id) }
            await manager.setActive(profile, active)
        }
    }

    private func delete(_ profile: HostProfile) {
        if renamingID == profile.id {
            renamingID = nil
            focusedRenameID = nil
        }
        if pendingEditProfileID == profile.id {
            pendingEditProfileID = nil
        }
        if selection == .profile(profile.id) { selection = .system }
        Task { await manager.deleteProfile(profile) }
    }
}
