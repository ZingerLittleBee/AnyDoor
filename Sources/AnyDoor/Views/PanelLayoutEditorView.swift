import PluginInterface
import PluginSupport
import SwiftUI

struct PanelLayoutEditorView: View {
    @State private var panel = PanelStore.shared
    @State private var frames: [PanelEntry.ID: CGRect] = [:]
    @State private var drag: PanelReorderSession?

    private static let coordinateSpace = "panelLayoutEditor"
    private static let previewWidth: CGFloat = 356
    private static let animation: Animation = .snappy(duration: 0.22)

    var body: some View {
        let entries = drag.map { panel.topLevelEntries.reordered(by: $0.order) } ?? panel.topLevelEntries
        HStack(alignment: .top, spacing: 16) {
            ScrollView {
                preview(entries)
                    .padding(.bottom, 14)
                    .overlayScrollers()
            }
            .frame(width: Self.previewWidth)
            hiddenTray(entries.filter { !$0.isVisible })
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func preview(_ entries: [PanelEntry]) -> some View {
        let layout = PanelLayout(entries: entries)
        let dragged = drag.flatMap { session in entries.first { $0.id == session.id } }
        return PanelSectionsView(
            layout: layout,
            activeSection: dragged?.builtinItem?.panelSection,
            sessionRow: { tile($0, style: .row, in: layout) },
            toggleTile: { tile($0, style: .cell, in: layout) },
            brightness: { tile($0, style: .slider, in: layout) },
            commandCell: { tile($0, style: .cell, in: layout) }
        )
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.03))
                .strokeBorder(Color.primary.opacity(0.14))
        }
        .overlay {
            if layout.isEmpty {
                LocalizedText(.panelEmptyTitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .overlay(alignment: .topLeading) {
            if let drag, let dragged {
                liftedTile(dragged, session: drag)
            }
        }
        .coordinateSpace(name: Self.coordinateSpace)
        .contentShape(Rectangle())
        .gesture(reorderGesture)
        .onPreferenceChange(PanelFrameKey.self) { value in
            MainThreadIsolation.run { frames = value }
        }
    }

    private func tile(_ entry: PanelEntry, style: PanelEditorTile.Style, in layout: PanelLayout) -> some View {
        let peers = peers(of: entry, in: layout)
        let index = peers.firstIndex(of: entry.id) ?? 0
        return PanelEditorTile(
            entry: entry,
            style: style,
            isReorderable: peers.count > 1,
            isLifted: drag?.id == entry.id,
            showsHoverControls: drag == nil,
            onHide: { setVisible(false, entry) },
            onMoveEarlier: index > 0 ? { move(entry, among: peers, to: index - 1) } : nil,
            onMoveLater: index < peers.count - 1 ? { move(entry, among: peers, to: index + 1) } : nil
        )
        .reportsPanelFrame(of: entry.id, in: Self.coordinateSpace)
    }

    private func liftedTile(_ entry: PanelEntry, session: PanelReorderSession) -> some View {
        PanelEditorTileContent(
            entry: entry,
            style: entry.builtinItem?.panelSection == .session ? .row : .cell
        )
        .frame(width: session.slotSize.width, height: session.slotSize.height)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.22))
                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                }
                .shadow(color: .black.opacity(0.28), radius: 7, y: 3)
        }
        .scaleEffect(session.isSettling ? 1 : 1.05)
        .position(session.center)
        .transaction { if !session.isSettling { $0.animation = nil } }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func hiddenTray(_ entries: [PanelEntry]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                LocalizedText(.settingsPanelHidden)
                Text(entries.count, format: .number).monospacedDigit()
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if entries.isEmpty {
                LocalizedText(.settingsPanelHiddenEmpty)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }

            ScrollView {
                VStack(spacing: 2) {
                    ForEach(entries) { entry in
                        PanelHiddenItemRow(entry: entry) { setVisible(true, entry) }
                    }
                }
                .overlayScrollers()
            }

            LocalizedText(.settingsPanelTip)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 14)
        }
        .frame(minWidth: 130, maxWidth: .infinity, alignment: .leading)
    }

    private var reorderGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.coordinateSpace))
            .onChanged { value in
                if drag == nil || drag?.isSettling == true {
                    drag = session(at: value.startLocation)
                }
                let target = drag?.targetIndex(for: value.location)
                drag?.follow(value.location)
                if let target {
                    withAnimation(Self.animation) { drag?.move(to: target) }
                }
            }
            .onEnded { _ in
                guard let session = drag, !session.isSettling else { return }
                commit(session.order)
                withAnimation(Self.animation) {
                    drag?.settle()
                } completion: {
                    if drag?.isSettling == true { drag = nil }
                }
            }
    }

    private func session(at pointer: CGPoint) -> PanelReorderSession? {
        let layout = PanelLayout(entries: panel.topLevelEntries)
        guard let entry = panel.topLevelEntries.first(where: { frames[$0.id]?.contains(pointer) == true }) else {
            return nil
        }
        return PanelReorderSession(
            id: entry.id,
            order: peers(of: entry, in: layout),
            frames: frames,
            pointer: pointer
        )
    }

    private func peers(of entry: PanelEntry, in layout: PanelLayout) -> [PanelEntry.ID] {
        guard let section = entry.builtinItem?.panelSection else { return [] }
        return layout.entries(in: section).map(\.id)
    }

    private func move(_ entry: PanelEntry, among peers: [PanelEntry.ID], to index: Int) {
        withAnimation(Self.animation) {
            commit(PanelDrag.reordered(peers, moving: entry.id, to: index))
        }
    }

    private func commit(_ order: [PanelEntry.ID]) {
        panel.reorderTopLevel(by: panel.topLevelEntries.reordered(by: order).compactMap(\.builtinItem))
    }

    private func setVisible(_ isVisible: Bool, _ entry: PanelEntry) {
        guard let item = entry.builtinItem else { return }
        withAnimation(Self.animation) { panel.setBuiltinVisibility(item, isVisible: isVisible) }
    }
}

private struct PanelEditorTile: View {
    enum Style {
        case row
        case cell
        case slider
    }

    let entry: PanelEntry
    let style: Style
    let isReorderable: Bool
    let isLifted: Bool
    let showsHoverControls: Bool
    let onHide: () -> Void
    let onMoveEarlier: (() -> Void)?
    let onMoveLater: (() -> Void)?

    @State private var isHovered = false

    private var isActive: Bool { isHovered && showsHoverControls }

    var body: some View {
        PanelEditorTileContent(entry: entry, style: style)
            .opacity(isLifted ? 0 : 1)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isActive || isLifted ? 0.08 : 0))
            }
            .contentShape(Rectangle())
            .hoverCursor(isReorderable ? .openHand : .arrow)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.localizedTitle())
            .accessibilityActions {
                if let onMoveEarlier { Button(L(.settingsPanelMoveEarlier), action: onMoveEarlier) }
                if let onMoveLater { Button(L(.settingsPanelMoveLater), action: onMoveLater) }
                Button(L(.settingsPanelHide), action: onHide)
            }
            .overlay(alignment: style == .cell ? .topTrailing : .trailing) {
                if isActive { hideButton }
            }
            .onHoverSafe { isHovered = $0 }
            .help(entry.localizedTitle())
    }

    private var hideButton: some View {
        Button(action: onHide) {
            Image(systemName: "minus")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 16, height: 16)
                .background(Circle().fill(Color.gray))
                .padding(3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverCursor(.pointingHand)
        .help(L(.settingsPanelHide))
        .accessibilityHidden(true)
    }
}

private struct PanelEditorTileContent: View {
    let entry: PanelEntry
    let style: PanelEditorTile.Style

    var body: some View {
        switch style {
        case .row:
            HStack(spacing: 8) {
                icon(size: 14).frame(width: 24)
                Text(entry.panelLabel())
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 28)
        case .cell:
            VStack(spacing: 2) {
                icon(size: 15).frame(height: 21)
                PanelItemLabel(text: entry.panelLabel())
            }
            .padding(.horizontal, 1)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .slider:
            HStack(spacing: 8) {
                Image(systemName: "sun.min.fill")
                Capsule()
                    .fill(Color.primary.opacity(0.18))
                    .frame(height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.accentColor).frame(width: 150)
                    }
                Image(systemName: "sun.max.fill")
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.leading, 12)
            .padding(.trailing, 28)
            .frame(height: 26)
        }
    }

    private func icon(size: CGFloat) -> some View {
        Image(systemName: entry.symbol)
            .font(.system(size: size))
            .opticallyCentered(symbol: entry.symbol, pointSize: size)
    }
}

private struct PanelHiddenItemRow: View {
    let entry: PanelEntry
    let onShow: () -> Void

    var body: some View {
        Button(action: onShow) {
            HStack(spacing: 8) {
                Image(systemName: entry.symbol)
                    .font(.system(size: 13))
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.localizedTitle())
                        .font(.system(size: 12))
                        .lineLimit(1)
                    if let section = entry.builtinItem?.panelSection {
                        LocalizedText(section.titleKey)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tint)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
        .buttonStyle(PanelItemButtonStyle())
        .hoverCursor(.pointingHand)
        .help(entry.localizedTitle())
        .accessibilityLabel(entry.localizedTitle())
        .accessibilityHint(L(.settingsPanelShow))
    }
}
