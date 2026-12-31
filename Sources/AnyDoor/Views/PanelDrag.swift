import CoreGraphics

/// Pure geometry + ordering helpers for the Panel and Quicklinks settings
/// drag-to-reorder gestures. Kept free of SwiftUI so the projection and reorder
/// math are unit-testable without a view.
enum PanelDrag {
    /// The insertion index a dragged row would land at, given the drag pointer's
    /// Y and the vertical midpoints of its *peers* (every same-group row **except
    /// the dragged one**). Equals the number of peers sitting above the pointer.
    ///
    /// Midpoints need not be sorted; the result is clamped to `0...peerMidYs.count`.
    static func dropIndex(pointerY: CGFloat, peerMidYs: [CGFloat]) -> Int {
        peerMidYs.reduce(into: 0) { count, midY in
            if midY < pointerY { count += 1 }
        }
    }

    static func nearestSlot(to pointer: CGPoint, in slots: [CGRect]) -> Int? {
        slots.indices.min { distance(pointer, slots[$0]) < distance(pointer, slots[$1]) }
    }

    private static func distance(_ pointer: CGPoint, _ slot: CGRect) -> CGFloat {
        hypot(pointer.x - slot.midX, pointer.y - slot.midY)
    }

    /// `items` with `dragged` lifted out and reinserted at `index` counted among
    /// the *remaining* elements (i.e. the value returned by `dropIndex`). The
    /// index is clamped, so an out-of-range drop stays valid.
    ///
    /// `items` is the group's full peer order including `dragged`; the result is
    /// the new order to hand to a `PanelStore` reorder method.
    static func reordered<T: Equatable>(_ items: [T], moving dragged: T, to index: Int) -> [T] {
        var others = items.filter { $0 != dragged }
        let clamped = max(0, min(index, others.count))
        others.insert(dragged, at: clamped)
        return others
    }

    static func replacing<T: Hashable>(_ reordered: [T], in items: [T]) -> [T] {
        let members = Set(reordered)
        var next = reordered.makeIterator()
        return items.map { members.contains($0) ? next.next() ?? $0 : $0 }
    }
}

extension [PanelEntry] {
    func reordered(by ids: [PanelEntry.ID]) -> [PanelEntry] {
        let entriesByID = Dictionary(map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let known = ids.filter { entriesByID[$0] != nil }
        return PanelDrag.replacing(known, in: map(\.id)).compactMap { entriesByID[$0] }
    }
}
