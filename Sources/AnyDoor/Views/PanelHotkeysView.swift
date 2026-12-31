import AppKit
import PluginInterface
import PluginSupport
import SwiftUI

struct PanelHotkeysView: View {
    @State private var panel = PanelStore.shared
    @State private var opener = SettingsOpener.shared
    @State private var hyperKey = HyperKeyService.shared
    @State private var query = ""
    @State private var showsAssignedOnly = false
    @State private var conflictAlert: HotkeyConflictAlert?
    @State private var pendingDelete: PendingDelete?
    @State private var showsDeleteConfirmation = false
    @State private var frames: [PanelEntry.ID: CGRect] = [:]
    @State private var drag: PanelReorderSession?
    @State private var recordingScrollTarget: PanelEntry.ID?

    private static let coordinateSpace = "panelHotkeys"
    private static let handleWidth: CGFloat = 20
    private static let animation: Animation = .snappy(duration: 0.2)

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }
    private var isFiltering: Bool { showsAssignedOnly || !trimmedQuery.isEmpty }

    var body: some View {
        let sections = visibleSections
        VStack(spacing: 6) {
            filterBar
            if sections.isEmpty {
                LocalizedText(.settingsPanelSearchEmpty)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                list(sections)
            }
        }
        .task(id: panel.appShortcutPaths.count) {
            AppIconCache.prewarm(Array(panel.appShortcutPaths.values))
        }
        .onChange(of: opener.pendingAppShortcutRecording, initial: true) { _, pending in
            guard pending != nil else { return }
            query = ""
            showsAssignedOnly = false
        }
        .hotkeyConflictAlert($conflictAlert)
        .alert(
            pendingDelete.map { L(.settingsPanelDeleteTitle, $0.appName) } ?? "",
            isPresented: $showsDeleteConfirmation,
            presenting: pendingDelete
        ) { item in
            Button(L(.settingsPanelCancel), role: .cancel) {}
            Button(L(.settingsPanelDeleteConfirm), role: .destructive) {
                panel.deleteAppShortcut(id: item.bindingID)
            }
        } message: { _ in
            LocalizedText(.settingsPanelDeleteMessage)
        }
    }

    private var filterBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L(.settingsPanelSearch), text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L(.settingsPanelSearchClear))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            }
            Toggle(isOn: $showsAssignedOnly) { LocalizedText(.settingsPanelAssignedOnly) }
                .toggleStyle(.button)
        }
        .padding(.leading, 16 + Self.handleWidth)
        .padding(.trailing, 16)
    }

    private func list(_ sections: [PanelHotkeySection]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(sections) { section in
                        header(section)
                        ForEach(section.entries) { row($0, in: section) }
                    }
                }
                .coordinateSpace(name: Self.coordinateSpace)
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .overlayScrollers()
                .onPreferenceChange(PanelFrameKey.self) { value in
                    MainThreadIsolation.run { frames = value }
                }
            }
            .onChange(of: recordingScrollTarget) { _, target in
                guard let target else { return }
                withAnimation(Self.animation) { proxy.scrollTo(target, anchor: .center) }
                recordingScrollTarget = nil
            }
        }
    }

    private func header(_ section: PanelHotkeySection) -> some View {
        HStack {
            LocalizedText(section.titleKey)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if section.kind == .apps {
                Button(action: addApp) {
                    Label { LocalizedText(.settingsPanelAddApp) } icon: { Image(systemName: "plus") }
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .hoverCursor(.pointingHand)
            }
        }
        .padding(.leading, Self.handleWidth)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private func row(_ entry: PanelEntry, in section: PanelHotkeySection) -> some View {
        let isLifted = drag?.id == entry.id
        return HStack(spacing: 8) {
            icon(entry)
            Text(entry.localizedTitle()).lineLimit(1)
            Spacer(minLength: 8)
            recorder(entry).frame(width: 150)
            deleteButton(entry).frame(width: 20)
        }
        .padding(.leading, Self.handleWidth)
        .frame(height: 34)
        .overlay(alignment: .leading) { dragHandle(entry, in: section) }
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.accentColor.opacity(isLifted ? 0.14 : 0))
        }
        .reportsPanelFrame(of: entry.id, in: Self.coordinateSpace)
        .id(entry.id)
    }

    @ViewBuilder
    private func icon(_ entry: PanelEntry) -> some View {
        if case let .appShortcut(id) = entry.source {
            AppShortcutIcon(path: panel.appShortcutPaths[id], fallbackSymbol: entry.symbol)
        } else {
            Image(systemName: entry.symbol).frame(width: 18)
        }
    }

    @ViewBuilder
    private func recorder(_ entry: PanelEntry) -> some View {
        if case let .appShortcut(id) = entry.source {
            HotkeyRecorder(
                hotkey: .constant(entry.hotkey),
                onChange: { commitHotkeyChange($0, for: entry, target: .appShortcut(id)) },
                allowsClear: false,
                recordingRequested: opener.pendingAppShortcutRecording == id,
                onRecordingRequestHandled: {
                    opener.pendingAppShortcutRecording = nil
                    recordingScrollTarget = entry.id
                }
            )
        } else if let item = entry.builtinItem {
            HotkeyRecorder(hotkey: .constant(entry.hotkey)) {
                commitHotkeyChange($0, for: entry, target: .builtin(item))
            }
        }
    }

    @ViewBuilder
    private func deleteButton(_ entry: PanelEntry) -> some View {
        if case let .appShortcut(id) = entry.source {
            Button {
                pendingDelete = PendingDelete(bindingID: id, appName: entry.localizedTitle())
                showsDeleteConfirmation = true
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L(.settingsPanelDeleteItemHelp, entry.localizedTitle()))
            .hoverCursor(.pointingHand)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func dragHandle(_ entry: PanelEntry, in section: PanelHotkeySection) -> some View {
        if isReorderable(section) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11))
                .foregroundStyle(drag?.id == entry.id ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .frame(width: Self.handleWidth)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .hoverCursor(.openHand)
                .gesture(reorderGesture(entry, in: section))
                .accessibilityHidden(true)
        }
    }

    private func isReorderable(_ section: PanelHotkeySection) -> Bool {
        switch section.kind {
        case .apps, .windows: return !isFiltering && section.entries.count > 1
        case .panel: return false
        }
    }

    private func reorderGesture(_ entry: PanelEntry, in section: PanelHotkeySection) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.coordinateSpace))
            .onChanged { value in
                if drag == nil {
                    drag = PanelReorderSession(
                        id: entry.id,
                        order: section.entries.map(\.id),
                        frames: frames,
                        pointer: value.startLocation
                    )
                }
                if let target = drag?.targetIndex(for: value.location) {
                    withAnimation(Self.animation) { drag?.move(to: target) }
                }
            }
            .onEnded { _ in
                guard let session = drag else { return }
                commit(session.order, in: section.kind)
                withAnimation(Self.animation) { drag = nil }
            }
    }

    private func commit(_ order: [PanelEntry.ID], in kind: PanelHotkeySection.Kind) {
        switch kind {
        case .apps:
            panel.reorderAppShortcuts(by: panel.appShortcutChildren.reordered(by: order).compactMap { entry in
                guard case let .appShortcut(id) = entry.source else { return nil }
                return id
            })
        case .windows:
            panel.reorderWindowChildren(by: panel.windowLayoutChildren.reordered(by: order).compactMap(\.builtinItem))
        case .panel:
            break
        }
    }

    private var visibleSections: [PanelHotkeySection] {
        let order = drag?.order ?? []
        let sections = PanelHotkeySection.sections(
            topLevel: panel.topLevelEntries,
            apps: panel.appShortcutChildren.reordered(by: order),
            brightness: [.brightnessUp, .brightnessDown].map(brightnessEntry),
            windows: panel.windowLayoutChildren.reordered(by: order)
        )
        guard isFiltering else { return sections }
        return sections.filtered(
            query: trimmedQuery,
            assignedOnly: showsAssignedOnly,
            hyperFlags: hyperKey.hyperModifierFlags
        )
    }

    private func brightnessEntry(_ item: BuiltinItem) -> PanelEntry {
        PanelEntry(
            id: PanelEntry.id(for: .builtin(item)),
            source: .builtin(item),
            displayOrder: item.defaultOrder,
            isVisible: true,
            hotkey: panel.hotkeyForBuiltin(item),
            title: "",
            subtitle: nil,
            symbol: item.symbol,
            kind: item.kind,
            toggleState: nil,
            permission: .notRequired
        )
    }

    private func commitHotkeyChange(
        _ newValue: HotkeyDescriptor?,
        for entry: PanelEntry,
        target: HotkeyConflictOwner.Target
    ) {
        if let newValue, let existing = panel.hotkeyConflict(for: newValue, excluding: target) {
            conflictAlert = HotkeyConflictAlert(
                hotkey: newValue,
                existingTitle: existing.localizedTitle,
                onReplace: {
                    panel.clearConflictingHotkey(existing.target)
                    apply(newValue, to: entry)
                }
            )
        } else {
            apply(newValue, to: entry)
        }
    }

    private func apply(_ hotkey: HotkeyDescriptor?, to entry: PanelEntry) {
        if case let .appShortcut(id) = entry.source {
            panel.updateAppShortcut(id: id, hotkey: hotkey)
        } else if let item = entry.builtinItem {
            panel.setBuiltinHotkey(item, hotkey: hotkey)
        }
    }

    private func addApp() {
        let apps = InstalledAppsScanner.scan()
        let excluded = Set(panel.appShortcutChildren.compactMap { entry -> String? in
            guard case let .appShortcut(id) = entry.source else { return nil }
            return panel.binding(id: id)?.appBundleID
        })
        SpotlightAppPickerWindowController.shared.show(apps: apps, excluded: excluded) { app in
            PanelStore.shared.addAppShortcut(
                appBundleID: app.bundleID,
                appName: app.displayName,
                appPath: app.path
            )
        }
    }
}

private struct AppShortcutIcon: View {
    let path: String?
    let fallbackSymbol: String
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 18, height: 18)
            } else {
                Image(systemName: fallbackSymbol).frame(width: 18)
            }
        }
        .task(id: path) {
            guard let path else { image = nil; return }
            if let cached = AppIconCache.cached(path) {
                image = cached
            } else {
                image = await AppIconCache.icon(for: path)
            }
        }
    }
}

private struct PendingDelete: Identifiable {
    let id = UUID()
    let bindingID: UUID
    let appName: String
}
