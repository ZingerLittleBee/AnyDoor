import Foundation
import PluginInterface

/// A single flat row in the Panel settings list: a section header, a top-level /
/// child entry, or a non-draggable adornment.
struct PanelSettingsRow: Identifiable {
    enum Content {
        case header(PanelSection)
        case entry(PanelEntry)
        case addApp
        case brightnessRecorders
    }
    let id: String
    let content: Content
    let group: PanelDragGroup
    let opacity: Double
    var isReorderable = false

    var isChild: Bool {
        switch content {
        case .header: return false
        case .addApp, .brightnessRecorders: return true
        case .entry: return group == .appChild || group == .windowChild
        }
    }
}

/// Pure flattening of Panel entries into the ordered row list rendered by
/// `PanelSettingsView`. Kept separate from the view so the sectioning and
/// (parent) collapse logic is unit-testable without SwiftUI.
///
/// Order: the sections of the menu-bar panel, each a header followed by its
/// entries in the order given (already sorted by `displayOrder` in
/// `PanelStore`); empty sections are skipped. App-shortcut children + the "add
/// app" row follow the `appShortcuts` parent; window children follow the
/// `windowLayout` parent; brightness recorders follow the `brightness` row. A
/// collapsed parent emits the parent row without its children.
enum PanelSettingsRowBuilder {
    static func build(
        topLevel: [PanelEntry],
        appChildren: [PanelEntry],
        windowChildren: [PanelEntry],
        collapsedParents: Set<BuiltinItem>
    ) -> [PanelSettingsRow] {
        let entriesBySection = topLevel.groupedByPanelSection()
        var rows: [PanelSettingsRow] = []

        for section in PanelSection.allCases {
            guard let entries = entriesBySection[section] else { continue }
            rows.append(PanelSettingsRow(
                id: "header:\(section)",
                content: .header(section),
                group: .fixed,
                opacity: 1.0
            ))
            for entry in entries {
                let opacity = entry.isVisible ? 1.0 : 0.5
                rows.append(PanelSettingsRow(
                    id: "top:\(entry.id)",
                    content: .entry(entry),
                    group: .topLevel(section),
                    opacity: opacity,
                    isReorderable: entries.count > 1
                ))
                guard case let .builtin(item) = entry.source, !collapsedParents.contains(item) else { continue }
                switch item {
                case .appShortcuts:
                    for child in appChildren {
                        rows.append(PanelSettingsRow(
                            id: "appChild:\(child.id)",
                            content: .entry(child),
                            group: .appChild,
                            opacity: child.isVisible ? opacity : 0.5,
                            isReorderable: appChildren.count > 1
                        ))
                    }
                    rows.append(PanelSettingsRow(
                        id: "addApp",
                        content: .addApp,
                        group: .fixed,
                        opacity: opacity
                    ))
                case .windowLayout:
                    for child in windowChildren {
                        rows.append(PanelSettingsRow(
                            id: "windowChild:\(child.id)",
                            content: .entry(child),
                            group: .windowChild,
                            opacity: opacity,
                            isReorderable: windowChildren.count > 1
                        ))
                    }
                case .brightness:
                    rows.append(PanelSettingsRow(
                        id: "brightnessRecorders",
                        content: .brightnessRecorders,
                        group: .fixed,
                        opacity: opacity
                    ))
                default:
                    break
                }
            }
        }

        return rows
    }
}
