public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct OverlayBar: Equatable, Sendable {
    let frame: CGRect
    let edges: Edge.Set

    func clearing(_ room: CGRect, gap: CGFloat) -> CGRect {
        let (top, bottom) = (edges.contains(.top) ? max(room.minY, frame.maxY + gap) : room.minY, edges.contains(.bottom) ? min(room.maxY, frame.minY - gap) : room.maxY)
        let (leading, trailing) = (edges.contains(.leading) ? max(room.minX, frame.maxX + gap) : room.minX, edges.contains(.trailing) ? min(room.maxX, frame.minX - gap) : room.maxX)
        return CGRect(x: leading, y: top, width: max(0, trailing - leading), height: max(0, bottom - top))
    }
}

struct OverlayBarKey: PreferenceKey {
    struct Mark {
        let bounds: Anchor<CGRect>
        let edges: Edge.Set
    }

    static var defaultValue: [Mark] { [] }

    static func reduce(value: inout [Mark], nextValue: () -> [Mark]) { value += nextValue() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func overlaysAvoid(_ edges: Edge.Set = .bottom) -> some View {
        transformAnchorPreference(key: OverlayBarKey.self, value: .bounds) { marks, bounds in marks.append(.init(bounds: bounds, edges: edges)) }
    }
}

extension [OverlayBar] {
    func room(for size: CGSize, in bounds: CGRect, at placement: UnitPoint, gap: CGFloat) -> CGRect {
        sequence(first: bounds) { room in
            let next = reduce(room) { room, bar in
                let resting = CGRect(x: room.minX + (room.width - size.width) * placement.x, y: room.minY + (room.height - size.height) * placement.y, width: size.width, height: size.height)
                return resting.intersects(bar.frame) ? bar.clearing(room, gap: gap) : room
            }
            return next == room ? nil : next
        }.prefix(count + 1).reduce(bounds) { _, room in room }
    }
}
