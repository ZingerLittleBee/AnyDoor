import SwiftUI

struct PanelReorderSession {
    let id: PanelEntry.ID
    private(set) var order: [PanelEntry.ID]
    private(set) var center: CGPoint
    private(set) var isSettling = false

    private let slots: [CGRect]
    private let grabOffset: CGSize
    private var index: Int

    init?(id: PanelEntry.ID, order: [PanelEntry.ID], frames: [PanelEntry.ID: CGRect], pointer: CGPoint) {
        let slots = order.compactMap { frames[$0] }
        guard order.count > 1, slots.count == order.count, let index = order.firstIndex(of: id) else { return nil }
        self.id = id
        self.order = order
        self.slots = slots
        self.index = index
        center = CGPoint(x: slots[index].midX, y: slots[index].midY)
        grabOffset = CGSize(width: pointer.x - center.x, height: pointer.y - center.y)
    }

    var slotSize: CGSize { slots[index].size }

    func targetIndex(for pointer: CGPoint) -> Int? {
        let nearest = PanelDrag.nearestSlot(to: pointer, in: slots)
        return nearest == index ? nil : nearest
    }

    mutating func follow(_ pointer: CGPoint) {
        center = CGPoint(x: pointer.x - grabOffset.width, y: pointer.y - grabOffset.height)
    }

    mutating func move(to index: Int) {
        order = PanelDrag.reordered(order, moving: id, to: index)
        self.index = index
    }

    mutating func settle() {
        isSettling = true
        center = CGPoint(x: slots[index].midX, y: slots[index].midY)
    }
}

struct PanelFrameKey: PreferenceKey {
    static let defaultValue: [PanelEntry.ID: CGRect] = [:]

    static func reduce(value: inout [PanelEntry.ID: CGRect], nextValue: () -> [PanelEntry.ID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    func reportsPanelFrame(of id: PanelEntry.ID, in coordinateSpace: String) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: PanelFrameKey.self,
                    value: [id: geometry.frame(in: .named(coordinateSpace))]
                )
            }
        }
    }
}
