public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct OverlayBar: Equatable, Sendable {
    let frame: CGRect
    let edges: Edge.Set
    var spacing: CGFloat?

    func clearing(_ room: CGRect, gap fallback: CGFloat) -> CGRect {
        let gap = spacing ?? fallback
        let (top, bottom) = (edges.contains(.top) ? max(room.minY, frame.maxY + gap) : room.minY, edges.contains(.bottom) ? min(room.maxY, frame.minY - gap) : room.maxY)
        let (leading, trailing) = (edges.contains(.leading) ? max(room.minX, frame.maxX + gap) : room.minX, edges.contains(.trailing) ? min(room.maxX, frame.minX - gap) : room.maxX)
        return CGRect(x: leading, y: top, width: max(0, trailing - leading), height: max(0, bottom - top))
    }
}

struct OverlayBarKey: PreferenceKey {
    struct Mark {
        let bounds: Anchor<CGRect>
        let edges: Edge.Set
        let spacing: CGFloat?
    }

    static var defaultValue: [Mark] { [] }

    static func reduce(value: inout [Mark], nextValue: () -> [Mark]) { value += nextValue() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func overlaysAvoid(_ edges: Edge.Set = .bottom, spacing: CGFloat? = nil) -> some View {
        transformAnchorPreference(key: OverlayBarKey.self, value: .bounds) { marks, bounds in marks.append(.init(bounds: bounds, edges: edges, spacing: spacing)) }
    }
}

extension [OverlayBar] {
    func room(for size: CGSize, in bounds: CGRect, at placement: UnitPoint, gap: CGFloat) -> CGRect {
        sequence(first: bounds) { room in
            let next = reduce(room) { room, bar in
                let resting = CGRect(origin: room.point(at: placement, fitting: size), size: size)
                return resting.intersects(bar.frame) ? bar.clearing(room, gap: gap) : room
            }
            return next == room ? nil : next
        }.prefix(count + 1).reduce(bounds) { _, room in room }
    }
}
