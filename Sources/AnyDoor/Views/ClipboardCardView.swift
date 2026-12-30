import ClipboardHistory
import PluginInterface
import PluginSupport
import SwiftUI
import UniformTypeIdentifiers

struct ClipboardCardView: View {
    let entry: ClipboardHistoryEntry
    let isSelected: Bool
    let presentation: ClipboardHistoryPresentationModel
    let onToggleFavorite: () -> Void
    var onEdit: (() -> Void)?
    var onCopy: (() -> Void)?
    var onPluginAction:
        (@MainActor (NativePluginID, PluginClipboardAction, PluginClipboardPayload) -> Void)?
    var onRevealInFinder: (() -> Void)?
    var onOpenFiles: (() -> Void)?
    var onSaveFiles: (() -> Void)?
    var onAssociateFile: ((UUID) -> Void)?
    var onReassociateFile: ((ClipboardHistoryFileLocationSelection) -> Void)?
    var onSetFileLocationPaused: ((ClipboardHistoryFileLocationSelection, Bool) -> Void)?
    var onRevealLinkedLocation: ((URL) -> Void)?
    var onToggleTag: ((String) -> Void)?
    var onNewTag: (() -> Void)?
    var onIgnoreSource: (() -> Void)?
    var onDelete: (() -> Void)?
    var menuSuppressed: () -> Bool = { false }

    @State private var previewMaterialization:
        ClipboardHistoryMaterialization?
    @State private var previewImage: NSImage?

    var body: some View {
        let materializationIdentity = presentation.materializationIdentity(for: entry)
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            preview(materializationIdentity: materializationIdentity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            ClipboardSyncFileControls(entry: entry, presentation: presentation)
                .padding(.horizontal, 8)
            if let status = entry.syncFileStatusText {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(8)
            }
        }
        .frame(width: 230, height: 230)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isSelected ? Color.accentColor : Color.clear,
                    lineWidth: 2
                )
        )
        .overlay {
            RightClickMenu(makeMenu: makeContextMenu)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(entry.presentationTitle)
        .task(id: materializationIdentity) {
            let cachedImage = presentation.cachedPreviewImage(
                forIdentity: materializationIdentity
            )
            previewImage = cachedImage
            if presentation.cachedMaterialization(
                for: entry.id,
                purpose: .preview
            ) == nil {
                previewMaterialization = nil
            }
            let loadedPreview = await presentation.materialization(
                for: entry.id,
                purpose: .preview,
                recordsFailure: false
            )
            guard !Task.isCancelled else { return }
            previewMaterialization = loadedPreview
            if (entry.presentationFacet == .image || entry.presentationFacet == .screenshot),
                previewImage == nil,
                let data = loadedPreview?.firstBitmapData
            {
                let decoded = await presentation.decodedPreviewImage(
                    from: data,
                    forIdentity: materializationIdentity
                )
                guard !Task.isCancelled else { return }
                previewImage = decoded
            }
        }
    }

    /// Lightweight payload used at right-click menu construction time so
    /// plugin action discovery stays synchronous without decrypting full-res
    /// `.hostAction` bitmaps on card mount.
    private var probePluginPayload: PluginClipboardPayload? {
        if let previewMaterialization,
            let mapped = ClipboardPluginPayloadMapper.payload(
                from: previewMaterialization,
                displayName: entry.presentationTitle
            )
        {
            return mapped
        }
        if entry.facets.contains(.image) || entry.facets.contains(.screenshot) {
            return .bitmap(data: Data(), displayName: entry.presentationTitle)
        }
        return nil
    }

    private func invokePluginAction(
        owner: NativePluginID,
        action: PluginClipboardAction,
        onPluginAction: @escaping @MainActor (
            NativePluginID,
            PluginClipboardAction,
            PluginClipboardPayload
        ) -> Void
    ) {
        let entryID = entry.id
        let displayName = entry.presentationTitle
        let model = self.presentation
        model.select(entryID)
        Task { @MainActor in
            guard let materialization = await model.materialization(
                for: entryID,
                purpose: .hostAction,
                usesCache: false,
                recordsFailure: true
            ) else {
                ClipboardHistoryActionFailurePresenter.present(
                    model.actionFailure
                )
                return
            }
            guard let payload = ClipboardPluginPayloadMapper.payload(
                from: materialization,
                displayName: displayName
            ) else {
                ClipboardHistoryActionFailurePresenter.present(
                    .operationUnavailable
                )
                return
            }
            onPluginAction(owner, action, payload)
        }
    }

    private func makeContextMenu() -> NSMenu {
        if menuSuppressed() { return NSMenu() }
        let menu = NSMenu()
        let canEdit = entry.hasTextConflict
            || previewMaterialization?.editableText != nil
            || (entry.facets.contains(.text)
                && (entry.facets.contains(.image) || entry.facets.contains(.screenshot))
                && presentation.supportsPlainTextPaste(for: entry.id))
        if canEdit, let onEdit {
            menu.addItem(
                ClosureMenuItem(
                    title: L(entry.hasTextConflict ? .clipboardTextConflict : .clipboardActionEdit),
                    systemImage: entry.hasTextConflict ? "arrow.triangle.2.circlepath" : "pencil",
                    handler: onEdit
                )
            )
        }
        if let onCopy {
            menu.addItem(
                ClosureMenuItem(
                    title: L(.clipboardActionCopy),
                    systemImage: "doc.on.doc",
                    handler: onCopy
                )
            )
        }
        if let onPluginAction, let probePayload = probePluginPayload {
            for (owner, action) in
                PluginRegistry.shared.clipboardActions(for: probePayload)
            {
                menu.addItem(
                    ClosureMenuItem(
                        title: L(raw: action.titleKey),
                        systemImage: action.symbol,
                        handler: {
                            invokePluginAction(
                                owner: owner,
                                action: action,
                                onPluginAction: onPluginAction
                            )
                        }
                    )
                )
            }
        }
        if entry.facets.contains(.file), let onRevealInFinder {
            menu.addItem(
                ClosureMenuItem(
                    title: L(.clipboardActionRevealInFinder),
                    systemImage: "folder",
                    handler: onRevealInFinder
                )
            )
        }
        if entry.facets.contains(.file) {
            if let onOpenFiles {
                menu.addItem(ClosureMenuItem(title: L(.clipboardActionOpenFiles), systemImage: "arrow.up.forward.app", handler: onOpenFiles))
            }
            if let onSaveFiles {
                menu.addItem(ClosureMenuItem(title: L(.clipboardActionSaveFiles), systemImage: "square.and.arrow.down", handler: onSaveFiles))
            }
            if let locations = makeLinkedLocationsMenu() { menu.addItem(locations) }
        }
        if let onIgnoreSource,
            let bundleID = entry.source.bundleIdentifier
        {
            menu.addItem(
                ClosureMenuItem(
                    title: L(
                        .clipboardActionIgnoreSource,
                        entry.source.displayName ?? bundleID
                    ),
                    systemImage: "nosign",
                    handler: onIgnoreSource
                )
            )
        }
        menu.addItem(
            ClosureMenuItem(
                title: L(
                    entry.isFavorite
                        ? .clipboardActionUnfavorite
                        : .clipboardActionFavorite
                ),
                systemImage: entry.isFavorite ? "star.slash" : "star",
                handler: onToggleFavorite
            )
        )
        if let submenu = makeTagSubmenu() {
            menu.addItem(submenu)
        }
        if let onDelete {
            menu.addItem(.separator())
            menu.addItem(
                ClosureMenuItem(
                    title: L(.clipboardActionDelete),
                    systemImage: "trash",
                    handler: onDelete
                )
            )
        }
        return menu
    }

    private func makeLinkedLocationsMenu() -> NSMenuItem? {
        guard !entry.linkedFileLocations.isEmpty else { return nil }
        let parent = NSMenuItem(title: L(.clipboardLinkedFileLocations), action: nil, keyEquivalent: "")
        let menu = NSMenu()
        let objectIDs = entry.linkedFileLocations.map(\.objectID).reduce(into: [UUID]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        for objectID in objectIDs {
            let locations = entry.linkedFileLocations.filter { $0.objectID == objectID }
            let destination: NSMenu
            if objectIDs.count > 1 {
                let name = entry.syncFiles.first { $0.id == objectID }?.displayName ?? locations.first?.url.lastPathComponent ?? ""
                let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                destination = NSMenu()
                item.submenu = destination
                menu.addItem(item)
            } else { destination = menu }
            for location in locations {
                let kind: L10n.Key = switch location.kind {
                case .original: .clipboardLinkedFileOriginal
                case .workingCopy: .clipboardLinkedFileWorkingCopy
                case .associated: .clipboardLinkedFileAssociated
                }
                let item = NSMenuItem(title: L(kind) + ": " + location.url.path, action: nil, keyEquivalent: "")
                item.toolTip = location.url.path
                let actions = NSMenu()
                let status = NSMenuItem(title: location.trackingStatusText, action: nil, keyEquivalent: "")
                status.isEnabled = false
                actions.addItem(status)
                actions.addItem(.separator())
                let selection = ClipboardHistoryFileLocationSelection(entryID: entry.id,
                    locationID: location.id, expectedRevision: location.revision)
                if location.applicationUpdateVersionID != nil {
                    actions.addItem(ClosureMenuItem(title: L(.clipboardApplicationUpdateTitle), systemImage: "arrow.down.app") {
                        Task { await presentation.beginApplicationUpdate(selection) }
                    })
                }
                if location.trackingActions.contains(.pause), let onRevealLinkedLocation {
                    actions.addItem(ClosureMenuItem(title: L(.clipboardActionRevealInFinder), systemImage: "folder") {
                        onRevealLinkedLocation(location.url)
                    })
                }
                for action in location.trackingActions {
                    switch action {
                    case .reassociate:
                        if let onReassociateFile {
                            actions.addItem(ClosureMenuItem(title: L(action.titleKey), systemImage: action.systemImage) {
                                onReassociateFile(selection)
                            })
                        }
                    case .pause, .resume, .retry:
                        if let onSetFileLocationPaused {
                            actions.addItem(ClosureMenuItem(title: L(action.titleKey), systemImage: action.systemImage) {
                                onSetFileLocationPaused(selection, action == .pause)
                            })
                        }
                    }
                }
                item.submenu = actions
                destination.addItem(item)
            }
            if entry.syncFiles.contains(where: { $0.id == objectID && $0.hasConflict }) || locations.contains(where: { $0.state == .conflict }) {
                destination.addItem(ClosureMenuItem(title: L(.clipboardFileConflictTitle), systemImage: "arrow.triangle.2.circlepath") {
                    Task { await presentation.beginFileConflict(entryID: entry.id, objectID: objectID) }
                })
            }
            if let onAssociateFile {
                destination.addItem(.separator())
                destination.addItem(ClosureMenuItem(title: L(.clipboardLinkedFileAssociate), systemImage: "link") {
                    onAssociateFile(objectID)
                })
            }
        }
        parent.submenu = menu
        return parent
    }

    private func makeTagSubmenu() -> NSMenuItem? {
        guard let onToggleTag, let onNewTag else { return nil }
        let parent = NSMenuItem(
            title: L(.clipboardActionAddToTag),
            action: nil,
            keyEquivalent: ""
        )
        parent.image = NSImage(
            systemSymbolName: "tag",
            accessibilityDescription: nil
        )
        let submenu = NSMenu()
        for tag in presentation.tags {
            let item = ClosureMenuItem(title: presentation.tagTitle(tag.id)) {
                onToggleTag(tag.id)
            }
            item.state = entry.tagIDs.contains(tag.id) ? .on : .off
            submenu.addItem(item)
        }
        if !submenu.items.isEmpty {
            submenu.addItem(.separator())
        }
        submenu.addItem(
            ClosureMenuItem(
                title: L(.clipboardTagNew),
                systemImage: "plus",
                handler: onNewTag
            )
        )
        parent.submenu = submenu
        return parent
    }

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                LocalizedText(entry.presentationTitleKey)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(entry.capturedAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if entry.hasTextConflict, let onEdit {
                Button(action: onEdit) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .help(L(.clipboardTextConflict))
                .accessibilityLabel(L(.clipboardTextConflict))
            }
            if entry.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.yellow)
            }
            sourceIcon
                .frame(width: 22, height: 22)
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var sourceIcon: some View {
        if let bundleID = entry.source.bundleIdentifier,
            let icon = AppIconCache.iconForBundleSync(bundleID)
        {
            Image(nsImage: icon)
                .resizable()
                .scaledToFit()
                .help(entry.source.displayName ?? "")
        }
    }

    @ViewBuilder
    private func preview(materializationIdentity: String) -> some View {
        switch entry.presentationFacet {
        case .text, .link, .email, .qrCode, .ocr:
            Text(entry.previewText ?? "")
                .font(.system(size: 13))
                .lineLimit(6)
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity,
                    alignment: .topLeading
                )
                .padding(8)
        case .color:
            swatchColor
                .overlay(alignment: .bottomLeading) {
                    Text(entry.previewText ?? "")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.black.opacity(0.35), in: Capsule())
                        .padding(8)
                }
        case .image, .screenshot:
            if let image = previewImage
                ?? presentation.cachedPreviewImage(
                    forIdentity: materializationIdentity
                )
            {
                imagePreview(image)
            } else {
                Image(systemName: "photo")
                    .imageScale(.large)
                    .foregroundStyle(.secondary)
            }
        case .video:
            VideoThumbnail(
                urls: previewMaterialization?.fileURLs ?? [],
                title: entry.presentationTitle
            )
        case .file:
            if let url = previewMaterialization?.fileURLs.first,
                UTType(filenameExtension: url.pathExtension)?
                    .conforms(to: .image) == true
            {
                FileThumbnail(url: url)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "doc.fill")
                        .imageScale(.large)
                    Text(entry.presentationTitle)
                        .font(.caption2)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                }
                .padding(8)
            }
        }
    }

    private var swatchColor: Color {
        if let color = previewMaterialization?.normalizedColor {
            return Color(nsColor: color)
        }
        return Color(colorLiteral: entry.previewText) ?? .black
    }

    private func imagePreview(_ image: NSImage) -> some View {
        Color.clear
            .overlay {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            }
            .clipped()
    }

    private struct VideoThumbnail: View {
        let urls: [URL]
        let title: String
        @Environment(\.displayScale) private var displayScale
        @State private var image: CGImage?

        private struct Request: Hashable {
            let urls: [URL]
            let maxPixel: Int
        }

        private var request: Request {
            Request(urls: urls, maxPixel: Int(ceil(230 * displayScale / 64)) * 64)
        }

        var body: some View {
            Group {
                if let image {
                    Color.clear.overlay {
                        Image(decorative: image, scale: displayScale)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                    }
                    .clipped()
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "video.fill")
                            .imageScale(.large)
                        Text(title)
                            .font(.caption2)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .padding(8)
                }
            }
            .task(id: request) {
                image = nil
                // A clipboard file group may put a document before its video.
                for url in request.urls {
                    guard !Task.isCancelled else { return }
                    let cover = await VideoThumbnailCache.thumbnail(at: url, maxPixel: request.maxPixel)
                    guard !Task.isCancelled else { return }
                    if let cover {
                        image = cover
                        return
                    }
                }
            }
        }
    }

    private struct FileThumbnail: View {
        let url: URL
        @State private var image: NSImage?

        var body: some View {
            Group {
                if let image {
                    Color.clear
                        .overlay {
                            Image(nsImage: image)
                                .resizable()
                                .interpolation(.high)
                                .scaledToFill()
                        }
                        .clipped()
                } else {
                    Image(systemName: "photo")
                        .imageScale(.large)
                        .foregroundStyle(.secondary)
                }
            }
            .task(id: url) {
                image = await FileThumbnailCache.thumbnail(at: url)
            }
        }
    }
}
