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
    var pending: HoverIntentState.Pending? { intent.pending }

    func acceptsPress(at time: TimeInterval, after delay: Duration) -> Bool { pointerOpenedAt.map { opened in time >= opened + delay / .seconds(1) } ?? true }

    mutating func resetPointer(_ resets: Bool = true) {
        (mustLeave, intent) = resets ? (false, HoverIntentState()) : (mustLeave, intent)
        pointerOpenedAt = isOpen ? pointerOpenedAt : nil
    }

    mutating func receive(_ event: Event?, in regions: [CGRect], dwell: HoverDwell?, at time: TimeInterval) {
        let wasOpen = isOpen
        switch (event, dwell) {
        case (.moved(let place, let isOverOwnWindow)?, let dwell?): point(inside: regions.contains { $0.includes(place) } || (wasOpen && isOverOwnWindow), dwell)
        case (.regionChanged(let place)?, let dwell?): point(inside: intent.isInside || regions.contains { $0.includes(place) }, dwell)
        case (.dwelled(let target)?, .some): intent.complete(target)
        case (.moved?, nil), (.regionChanged?, nil), (.dwelled?, nil), (nil, _): ()
        case (.clicked?, _), (.opened?, _): (mustLeave, isOpened) = (false, true)
        case (.closed?, _): (mustLeave, isOpened, intent) = (intent.isInside, false, HoverIntentState())
        case (.stopped?, _): (mustLeave, isOpened, intent) = (false, false, HoverIntentState())
        case (.held(let id)?, _): holds.insert(id)
        case (.released(let id)?, _): holds.remove(id)
        }
        pointerOpenedAt =
            switch (event, wasOpen, isOpen) {
            case (_, true, true): pointerOpenedAt
            case (.moved?, false, true), (.regionChanged?, false, true), (.dwelled?, false, true), (.clicked?, false, true): time
            case (_, false, true), (_, _, false): nil
            }
    }

    private mutating func point(inside: Bool, _ dwell: HoverDwell) {
        mustLeave = mustLeave && inside
        intent.move(inside: inside && !mustLeave, dwell: inside && isOpened ? .immediate : dwell)
        isOpened = isOpened && !inside
    }
}

struct NotchSwipe: Equatable, Sendable {
    private var travel: CGFloat?

    func next(on event: WheelEvent, isInside: Bool, distance: CGFloat, lineHeight: @autoclosure () -> CGFloat = 1) -> (state: Self, opens: Bool?) {
        let delta = event.delta.dy * (event.unit == .lines ? lineHeight() : 1)
        let rise = delta.isFinite ? delta : 0
        let (moved, isOver, isMoving): (CGFloat?, Bool, Bool) =
            switch event.timing.stage {
            case .gesture(.began): (isInside ? rise : nil, false, rise != 0)
            case .gesture(.changed): (travel.map { $0 + rise }, false, rise != 0)
            case .gesture(.ended): (travel.map { $0 + rise }, true, rise != 0)
            case .gesture(.cancelled): (nil, true, false)
            case .ignored, .preview, .impulse, .momentum: (travel, false, false)
            }
        let opens = moved.flatMap { travel in isMoving && travel.isFinite && travel != 0 && abs(travel) >= distance ? travel > 0 : nil }
        return (Self(travel: isOver || opens != nil ? nil : moved), opens)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGRect { func includes(_ point: CGPoint) -> Bool { isFiniteNonEmpty && (minX...maxX).contains(point.x) && (minY...maxY).contains(point.y) } }
