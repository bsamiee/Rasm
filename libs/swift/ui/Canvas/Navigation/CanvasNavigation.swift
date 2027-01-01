public import AppKit
internal import CasePaths
public import CoreGraphics
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CanvasNavigation: OptionSet, Sendable {
    public static let pan = Self(rawValue: 1 << 0)
    public static let magnify = Self(rawValue: 1 << 1)
    public static let rotate = Self(rawValue: 1 << 2)
    public static let wheel = Self(rawValue: 1 << 3)
    public static let keyboard = Self(rawValue: 1 << 4)
    public static let pointer: Self = [.pan, .magnify, .rotate, .wheel]
    public static let standard: Self = [.pointer, .keyboard]

    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    func permits(_ source: CanvasGesture.Source) -> Bool { source == .transform ? !isDisjoint(with: [.magnify, .rotate]) : contains(.pan) }
}

public struct CanvasWheelPolicy: Equatable, Sendable {
    public enum ZoomDirection: Equatable, Sendable {
        case scrolling
        case physical
    }

    public static let standard = Self()

    public let zoomModifiers: NSEvent.ModifierFlags
    public let panPointsPerLine: CGSize
    public let zoomPointsPerLine: CGFloat
    public let zoomDistance: CGFloat
    public let zoomDirection: ZoomDirection
    public let capturesPanAtEdges: Bool?

    public init(
        zoomModifiers: NSEvent.ModifierFlags = [.command, .control], panPointsPerLine: CGSize = CGSize(width: 10, height: 10), zoomPointsPerLine: CGFloat = 10, zoomDistance: CGFloat = 100,
        zoomDirection: ZoomDirection = .physical, capturesPanAtEdges: Bool? = nil
    ) {
        self.zoomModifiers = zoomModifiers
        self.panPointsPerLine = CGSize(width: panPointsPerLine.width.isFinite ? max(0, panPointsPerLine.width) : 0, height: panPointsPerLine.height.isFinite ? max(0, panPointsPerLine.height) : 0)
        self.zoomPointsPerLine = zoomPointsPerLine.isFinite ? max(0, zoomPointsPerLine) : 0
        self.zoomDistance = zoomDistance.isFinite && zoomDistance > 0 ? zoomDistance : Self.standard.zoomDistance
        self.zoomDirection = zoomDirection
        self.capturesPanAtEdges = capturesPanAtEdges
    }
}

enum CanvasWheelMode: Equatable, Sendable {
    case pan
    case zoom(anchor: CGPoint)

    init(_ sample: WheelEvent, at anchor: CGPoint, policy: CanvasWheelPolicy) { self = sample.modifiers.isDisjoint(with: policy.zoomModifiers) ? .pan : .zoom(anchor: anchor) }

    func applying(_ sample: WheelEvent, to viewport: CanvasViewport, policy: CanvasWheelPolicy) -> CanvasViewport {
        switch self {
        case _ where !sample.hasMotion || sample.timing.phase.contains(.cancelled): return viewport
        case .pan:
            let delta = sample.points(lineSize: policy.panPointsPerLine)
            return viewport.translated(by: CGSize(width: delta.dx, height: delta.dy))
        case .zoom(let anchor) where !sample.timing.isMomentum:
            let delta = sample.points(lineSize: CGSize(width: 0, height: policy.zoomPointsPerLine)).dy
            let direction = policy.zoomDirection == .physical && sample.isDirectionInvertedFromDevice ? -delta : delta
            let distance = direction / policy.zoomDistance
            let multiplier = exp(distance)
            let scale = multiplier.isNormal ? viewport.scale * multiplier : exp(log(viewport.scale) + distance)
            return viewport.transformed(to: scale, anchoredAt: anchor)
        case .zoom: return viewport
        }
    }
}

struct CanvasScroll {
    let mode: CanvasWheelMode
    let policy: CanvasWheelPolicy
    let position: CanvasViewport
    let applied: CanvasViewport

    var navigation: CanvasNavigation { mode == .pan ? [.wheel, .pan] : [.wheel, .magnify] }
}

struct CanvasNavigator {
    private(set) var viewport: CanvasViewport
    private(set) var motion: CanvasMotion?
    private(set) var displaced: Set<CanvasGesture.Source>
    let time: TimeInterval
    let extent: CanvasExtent
    let navigation: CanvasNavigation
    let snapping: CanvasSnapping
    let style: CanvasStyle
    let spring: Spring?

    private var activeDrag: CanvasDrag? { motion?.dragging.flatMap { drag in drag.origin == viewport && navigation.permits(drag.source) ? drag : nil } }

    var live: CanvasViewport { activeDrag.map { shown($0.preview, by: $0.source) } ?? viewport.settled }

    // --- [PLACEMENT]

    func starting(at displayed: CanvasViewport?) -> CanvasViewport {
        switch displayed {
        case let frame? where frame.viewportSize == viewport.viewportSize && frame.backingScale == viewport.backingScale && frame.scaleRange == viewport.scaleRange:
            return (motion?.applied ?? viewport.settled) == viewport ? frame.settled : viewport.settled
        default: return live
        }
    }

    private func worldStep(in position: CanvasViewport) -> CGFloat? { snapping.worldStep(in: position, grid: style.grid) }
    private func snapped(_ position: CanvasViewport) -> CanvasViewport { worldStep(in: position).map { position.snapped(to: $0, within: extent.region) } ?? position }
    private func shown(_ position: CanvasViewport, by source: CanvasGesture.Source) -> CanvasViewport { source == .transform ? position : snapped(position) }

    private func stepped(from origin: CanvasViewport, toward target: CanvasViewport) -> CanvasViewport {
        let step = worldStep(in: origin)
        let reached = (step.map { origin.advanced(toward: target, covering: $0) } ?? target).constrained(to: extent.region)
        return (step.map { reached.snapped(to: $0, within: extent.region) } ?? reached).keepingFit(of: origin)
    }

    private func displacing(_ source: CanvasGesture.Source) -> Self {
        var next = self
        next.displaced.insert(source)
        return next
    }

    private func moving(to target: CanvasViewport, with next: CanvasMotion? = nil, releasing source: CanvasGesture.Source? = nil) -> Self {
        var moved = self
        (moved.viewport, moved.motion) = (target, next)
        return switch motion?.dragging?.source {
        case let held? where held != source && held != next?.dragging?.source: moved.displacing(held)
        case .some, nil: moved
        }
    }

    // --- [GESTURES]

    func beginning(_ input: CanvasGesture, displayed: @autoclosure () -> CanvasViewport? = nil) -> Self? {
        switch motion?.dragging {
        case _ where !navigation.permits(input.source) || displaced.contains(input.source): return nil
        case let held? where input.source != .transform || held.source == .transform || activeDrag == nil: return nil
        default:
            let start = starting(at: displayed())
            let owner = motion?.flying?.applied == viewport ? viewport.settled : viewport
            let drag = CanvasDrag(input.source, from: start, owning: owner, within: extent)
            return moving(to: drag.origin, with: .dragging(drag.tracking(input, within: extent)))
        }
    }

    func tracking(_ input: CanvasGesture) -> Self? {
        switch activeDrag {
        case _ where displaced.contains(input.source): nil
        case let drag? where drag.source == input.source: moving(to: viewport, with: .dragging(drag.tracking(input, within: extent)))
        case .some: displacing(input.source)
        case nil where motion?.dragging != nil: cancelled.displacing(input.source)
        case nil: navigation.permits(input.source) ? nil : displacing(input.source)
        }
    }

    func finishing(_ input: CanvasGesture) -> Self? {
        switch activeDrag {
        case let drag? where drag.source == input.source:
            let final = drag.tracking(input, within: extent)
            let coast = spring == nil ? nil : final.coasting(after: input, within: extent, style: style)
            let applied = shown(coast == nil ? final.preview.constrained(to: extent.region) : final.preview, by: input.source)
            return moving(to: applied, with: coast.map { .flying(CanvasFlight(course: .coast($0.course), since: $0.since, applied: applied)) }, releasing: input.source)
        default: return motion?.dragging?.source == input.source || displaced.contains(input.source) ? ending(input.source) : nil
        }
    }

    func ending(_ source: CanvasGesture.Source) -> Self {
        var next = motion?.dragging?.source == source ? cancelled : self
        next.displaced.remove(source)
        return next
    }

    // --- [WHEEL]

    var releasingWheel: Self? { motion?.scrolling == nil ? nil : cancelled }

    func scrolling(_ sample: WheelEvent, from onset: WheelEvent? = nil, at anchor: CGPoint = .zero, displayed: CanvasViewport? = nil) -> Self? {
        let stage = sample.timing.stage
        let held = motion?.scrolling.flatMap { $0.applied == viewport ? $0 : nil }
        let incoming = onset.map { initial in
            let position = stage == .impulse && motion?.flying == nil ? viewport.settled : starting(at: displayed)
            return CanvasScroll(mode: CanvasWheelMode(initial, at: anchor, policy: style.wheelPolicy), policy: style.wheelPolicy, position: position, applied: viewport)
        }
        switch incoming ?? held {
        case let scroll? where motion?.dragging == nil && navigation.isSuperset(of: scroll.navigation):
            let (origin, mode, policy) = (scroll.position, scroll.mode, scroll.policy)
            let target = mode.applying(sample, to: origin, policy: policy)
            let isStep = mode == .pan && sample.unit == .lines && stage == .impulse
            let position = isStep ? stepped(from: origin, toward: target) : target.constrained(to: extent.region).keepingFit(of: origin)
            let applied = position == origin ? viewport : mode == .pan && !isStep ? snapped(position) : position
            let captures = policy.capturesPanAtEdges ?? (extent.rubberBand != nil)
            let capturesEdge = captures && mode == .pan && sample.hasMotion && !sample.timing.phase.contains(.cancelled) && sample.points(lineSize: policy.panPointsPerLine) != .zero
            let sequence: CanvasScroll? =
                switch stage {
                case .impulse: held.map { CanvasScroll(mode: $0.mode, policy: $0.policy, position: applied, applied: applied) }
                case .gesture(.cancelled), .momentum(.ended), .momentum(.cancelled): nil
                case .gesture(.ended) where mode != .pan: nil
                default: CanvasScroll(mode: mode, policy: policy, position: position, applied: applied)
                }
            return onset == nil || position != origin || capturesEdge ? moving(to: applied, with: sequence.map(CanvasMotion.scrolling)) : nil
        case .some, nil: return onset == nil ? releasingWheel : nil
        }
    }

    // --- [COMMANDS]

    var homing: Self? {
        let current = viewport.settled
        let home =
            switch navigation {
            case let allowed where allowed.contains(.magnify): extent.content.flatMap { current.fitted(to: $0, policy: extent.fit) } ?? current.centering(on: .zero, scale: 1)
            case let allowed where allowed.contains(.pan): current.centering(on: extent.content.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero)
            default: current
            }
        let target = home.constrained(to: extent.region)
        return target == current ? nil : moving(to: target)
    }

    func target(for action: CanvasZoomAction, from position: CanvasViewport, at anchor: CGPoint? = nil) -> CanvasViewport? {
        action.target(from: position, within: extent, step: style.zoomStepFactor, navigation: navigation, anchor: anchor)
    }

    func zooming(_ action: CanvasZoomAction?, at anchor: CGPoint? = nil) -> Self? {
        let start = live
        return action.flatMap { target(for: $0, from: viewport.requested ?? start, at: anchor) }.map { flying(from: start, to: $0) }
    }

    func magnifying(from start: CanvasViewport, at anchor: CGPoint, onto subject: CGRect?) -> Self? {
        let target = start.magnifying(at: anchor, onto: subject, within: extent, style: style)
        return navigation.contains(.magnify) && target != start ? flying(from: start, to: target) : nil
    }

    func panning(toward edge: SwiftUI.Edge, by step: CGSize, multiplier: CGFloat = 1) -> Self? {
        let (current, direction) = (viewport.settled, edge.outwardNormal)
        let travel = CGSize(width: -direction.dx * step.width * multiplier, height: -direction.dy * step.height * multiplier)
        let target = stepped(from: current, toward: current.translated(by: travel))
        return navigation.contains(.pan) && target != current ? moving(to: target) : nil
    }

    // --- [FLIGHT]

    private var following: Self? { viewport.destination.map { flying(from: viewport.settled, to: $0.constrained(to: extent.region)) } }

    var advancing: Self? {
        switch motion?.flying {
        case let flight? where spring != nil && flight.applied == viewport:
            let (position, isUnderway) = flight.reading(at: time)
            let next =
                switch flight.course {
                case .coast: snapped(isUnderway ? position : position.constrained(to: extent.region))
                case .glide(let glide): isUnderway ? position.constrained(to: extent.region).flying(to: glide.target) : position
                }
            return moving(to: next, with: isUnderway ? .flying(CanvasFlight(course: flight.course, since: flight.since, applied: next)) : nil)
        case .some: return landing
        case nil: return nil
        }
    }

    var landing: Self? {
        switch motion?.flying {
        case let flight? where flight.applied == viewport: moving(to: viewport.destination ?? viewport.constrained(to: extent.region))
        case .some: reconciled
        case nil: nil
        }
    }

    private func flying(from start: CanvasViewport, to target: CanvasViewport) -> Self {
        let velocity = motion?.flying.flatMap { $0.applied == viewport ? $0.zoomVelocity(at: time) : nil } ?? 0
        let glide = spring.flatMap { CanvasGlide(from: start, to: target, zoomVelocity: velocity, spring: $0) }
        let departing = glide == nil ? target : start.flying(to: target)
        return moving(to: departing, with: glide.map { .flying(CanvasFlight(course: .glide($0), since: time, applied: departing)) })
    }

    // --- [INTERRUPTION]

    var cancelled: Self {
        switch motion {
        case let motion? where motion.applied != viewport: moving(to: viewport)
        case .flying(let flight)? where flight.course.is(\.glide): moving(to: viewport.settled)
        case .dragging?, .flying?: following ?? moving(to: viewport.constrained(to: extent.region))
        case .scrolling?: following ?? moving(to: viewport)
        case nil: self
        }
    }

    var interrupted: Self? { motion.flatMap { motion in motion.is(\.scrolling) ? nil : cancelled } }
    var reconciled: Self? {
        switch motion {
        case let motion? where motion.applied != viewport: following ?? moving(to: viewport)
        case .dragging? where activeDrag == nil: cancelled
        case .scrolling(let scroll)? where !navigation.isSuperset(of: scroll.navigation): cancelled
        case .flying(let flight)? where flight.course.is(\.coast) && !navigation.contains(.pan): cancelled
        case .some: nil
        case nil: following
        }
    }
}
