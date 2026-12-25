internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

struct NotchHover: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case moved(to: CGPoint, isOverOwnWindow: Bool = false)
        case regionChanged(under: CGPoint)
        case dwelled(target: Bool)
        case clicked
        case opened
        case closed
        case stopped
        case held(UUID)
        case released(UUID)
    }

    private var intent = HoverIntentState()
    private var isOpened = false
    private var mustLeave = false
    private var holds: Set<UUID> = []
    private var pointerOpenedAt: TimeInterval?

    var isOpen: Bool { intent.isEngaged || isOpened || !holds.isEmpty }
    var pendingTarget: Bool? { intent.pendingTarget }

    func acceptsPress(at time: TimeInterval, after delay: Duration) -> Bool { pointerOpenedAt.map { opened in .seconds(time - opened) >= delay } ?? true }

    mutating func receive(_ event: Event, in regions: [CGRect], dwell: HoverDwell?, at time: TimeInterval) {
        let wasOpen = isOpen
        switch (event, dwell) {
        case (.moved(let place, let isOverOwnWindow), let dwell?): point(inside: regions.contains { $0.includes(place) } || (wasOpen && isOverOwnWindow), dwell)
        case (.regionChanged(let place), let dwell?): point(inside: intent.isInside || regions.contains { $0.includes(place) }, dwell)
        case (.dwelled(let target), let dwell?): intent = intent.next(on: .dwellCompleted(target: target), dwell: dwell).state
        case (.moved, nil), (.regionChanged, nil), (.dwelled, nil): break
        case (.clicked, _), (.opened, _): (mustLeave, isOpened) = (false, true)
        case (.closed, _): (mustLeave, isOpened, intent) = (intent.isInside, false, HoverIntentState())
        case (.stopped, _): (mustLeave, isOpened, intent) = (false, false, HoverIntentState())
        case (.held(let id), _): holds.insert(id)
        case (.released(let id), _): holds.remove(id)
        }
        pointerOpenedAt =
            switch (event, wasOpen, isOpen) {
            case (_, true, true): pointerOpenedAt
            case (.moved, false, true), (.regionChanged, false, true), (.dwelled, false, true), (.clicked, false, true): time
            case (_, false, true), (_, _, false): nil
            }
    }

    private mutating func point(inside: Bool, _ dwell: HoverDwell) {
        mustLeave = mustLeave && inside
        intent = intent.next(on: .pointerChanged(inside: inside && !mustLeave), dwell: inside && isOpened ? .immediate : dwell).state
        isOpened = isOpened && !inside
    }
}

struct NotchSwipe: Equatable, Sendable {
    private var travel: CGFloat = 0
    private var hasFired = true

    func next(on event: WheelEvent, isInside: Bool, distance: CGFloat) -> (state: Self, opens: Bool?) {
        var next = self
        switch event.timing.stage {
        case .gesture(.began): (next.travel, next.hasFired) = (event.delta.dy, !isInside)
        case .gesture(.changed): next.travel += event.delta.dy
        case .gesture(.ended), .gesture(.cancelled): next.hasFired = true
        case .ignored, .preview, .impulse, .momentum: break
        }
        let fires = !next.hasFired && abs(next.travel) >= distance
        next.hasFired = next.hasFired || fires
        return (next, fires ? next.travel > 0 : nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { func includes(_ point: CGPoint) -> Bool { isFiniteNonEmpty && (minX...maxX).contains(point.x) && (minY...maxY).contains(point.y) } }
