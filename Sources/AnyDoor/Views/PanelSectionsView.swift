import SwiftUI

struct PanelSectionsView<SessionRow: View, ToggleTile: View, Brightness: View, CommandCell: View>: View {
    let layout: PanelLayout
    var activeSection: PanelSection?
    @ViewBuilder let sessionRow: (PanelEntry) -> SessionRow
    @ViewBuilder let toggleTile: (PanelEntry) -> ToggleTile
    @ViewBuilder let brightness: (PanelEntry) -> Brightness
    @ViewBuilder let commandCell: (PanelEntry) -> CommandCell

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            toggleCards

            ForEach(layout.entries(in: .brightness)) { entry in
                brightness(entry)
                    .panelCard()
                    .modifier(group(.brightness))
            }

            let desktop = layout.entries(in: .desktop)
            if !desktop.isEmpty {
                toggleGrid(desktop, columns: 4)
                    .padding(5)
                    .panelCard()
                    .modifier(group(.desktop))
            }

            ForEach(layout.commandRows, id: \.first?.id) { blocks in
                HStack(alignment: .top, spacing: 0) {
                    ForEach(blocks) { commandBlock($0) }
                }
            }
        }
    }

    @ViewBuilder
    private var toggleCards: some View {
        let session = layout.entries(in: .session)
        let quick = layout.entries(in: .quickToggles)
        if !session.isEmpty || !quick.isEmpty {
            HStack(spacing: 10) {
                if !session.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(session) { sessionRow($0) }
                    }
                    .padding(5)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .panelCard()
                    .modifier(group(.session))
                }
                if !quick.isEmpty {
                    toggleGrid(quick, columns: session.isEmpty ? 4 : 2)
                        .padding(5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .panelCard()
                        .modifier(group(.quickToggles))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func toggleGrid(_ entries: [PanelEntry], columns: Int) -> some View {
        PanelGridLayout(columns: columns) {
            ForEach(entries) { toggleTile($0) }
        }
    }

    private func commandBlock(_ block: PanelLayout.Block) -> some View {
        PanelCommandGroup(titleKey: block.section.titleKey, columns: block.columns) {
            ForEach(block.entries) { commandCell($0) }
        }
        .modifier(group(block.section))
    }

    private func group(_ section: PanelSection) -> PanelSectionGroup {
        PanelSectionGroup(section: section, isDimmed: activeSection != nil && activeSection != section)
    }
}

struct PanelCommandGroup<Cells: View>: View {
    let titleKey: L10n.Key
    let columns: Int
    @ViewBuilder let cells: Cells

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            LocalizedText(titleKey)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .accessibilityAddTraits(.isHeader)
            PanelGridLayout(columns: columns) { cells }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct PanelSectionGroup: ViewModifier {
    let section: PanelSection
    let isDimmed: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isDimmed ? 0.35 : 1)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(L(section.titleKey))
            .accessibilitySortPriority(section.readingPriority)
    }
}

private struct PanelGridLayout: Layout {
    let columns: Int

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width
            ?? (subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0) * CGFloat(columns)
        return CGSize(width: width, height: rowHeights(width: width, subviews: subviews).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let cellWidth = bounds.width / CGFloat(columns)
        var y = bounds.minY
        for (row, height) in rowHeights(width: bounds.width, subviews: subviews).enumerated() {
            for (column, subview) in subviews.dropFirst(row * columns).prefix(columns).enumerated() {
                subview.place(
                    at: CGPoint(x: bounds.minX + CGFloat(column) * cellWidth, y: y),
                    proposal: ProposedViewSize(width: cellWidth, height: height)
                )
            }
            y += height
        }
    }

    private func rowHeights(width: CGFloat, subviews: Subviews) -> [CGFloat] {
        let cell = ProposedViewSize(width: width / CGFloat(columns), height: nil)
        return stride(from: 0, to: subviews.count, by: columns).map { start in
            subviews.dropFirst(start).prefix(columns).map { $0.sizeThatFits(cell).height }.max() ?? 0
        }
    }
}
