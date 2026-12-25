internal import CoreGraphics
internal import Desktop
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct NotchHover: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case moved(to: CGPoint, isOverOwnWindow: Bool = false)
        case regionChanged(under: CGPoint)
        case opened
        case closed
        case held(UUID)
        case released(UUID)
    }

    private var isHovered = false
    private var holds: Set<UUID> = []
    private var pointerOpenedAt: TimeInterval?

    var isOpen: Bool { isHovered || !holds.isEmpty }

    func acceptsPress(at time: TimeInterval, after delay: Duration) -> Bool { pointerOpenedAt.map { opened in .seconds(time - opened) >= delay } ?? true }

    mutating func receive(_ event: Event, in region: CGRect, at time: TimeInterval) {
        let wasOpen = isOpen
        switch event {
        case .moved(let point, let isOverOwnWindow): isHovered = region.includes(point) || (isOpen && isOverOwnWindow)
        case .regionChanged(let point): isHovered = isHovered || region.includes(point)
        case .opened: isHovered = true
        case .closed: isHovered = false
        case .held(let id): holds.insert(id)
        case .released(let id): holds.remove(id)
        }
        pointerOpenedAt =
            switch (event, wasOpen, isOpen) {
            case (_, true, true): pointerOpenedAt
            case (.moved, false, true), (.regionChanged, false, true): time
            case (_, false, true), (_, _, false): nil
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { func includes(_ point: CGPoint) -> Bool { isFiniteNonEmpty && (minX...maxX).contains(point.x) && (minY...maxY).contains(point.y) } }
