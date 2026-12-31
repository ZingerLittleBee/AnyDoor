/// Which reorderable group a flat Panel-settings list row belongs to.
///
/// The Panel settings list is a flat `VStack` of rows (top-level built-ins under
/// a header per panel section, plus app-shortcut children and window-layout
/// children, all individually draggable). Reordering is a custom `DragGesture`
/// on each row's handle (see `PanelDrag`); every row carries the group it is
/// allowed to reorder within, so a drag stays confined to its siblings.
enum PanelDragGroup: Equatable {
    /// A top-level row (built-in command). It reorders within its panel section,
    /// because the menu-bar panel only honours order inside a section.
    case topLevel(PanelSection)
    case appChild
    case windowChild
    /// Non-draggable rows (section headers, the "add app" button, brightness
    /// recorders).
    case fixed
}
