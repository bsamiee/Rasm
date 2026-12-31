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
        switch (self, sample.hasMotion && !sample.timing.phase.contains(.cancelled)) {
        case (.pan, true):
            let delta = sample.points(lineSize: policy.panPointsPerLine)
            return viewport.translated(by: CGSize(width: delta.dx, height: delta.dy))
        case (.zoom(let anchor), true) where !sample.timing.isMomentum:
            let delta = sample.unit == .points ? sample.delta.dy : sample.delta.dy * policy.zoomPointsPerLine
            let direction = policy.zoomDirection == .physical && sample.isDirectionInvertedFromDevice ? -delta : delta
            let multiplier = exp(direction / policy.zoomDistance)
            let scale = multiplier == 0 ? viewport.scaleRange.lowerBound : viewport.scale * multiplier
            return viewport.transformed(to: scale, anchoredAt: anchor)
        case (.pan, false), (.zoom, _): return viewport
        }
    }
}

struct CanvasScroll {
    let mode: CanvasWheelMode
    let policy: CanvasWheelPolicy
    var position: CanvasViewport
    var applied: CanvasViewport

    var navigation: CanvasNavigation {
        switch mode {
        case .pan: [.wheel, .pan]
        case .zoom: [.wheel, .magnify]
        }
    }

    func continues(after stage: WheelEvent.Timing.Stage) -> Bool {
        switch (stage, mode) {
        case (.gesture(.cancelled), _), (.momentum(.ended), _), (.momentum(.cancelled), _), (.gesture(.ended), .zoom): false
        case (.ignored, _), (.preview, _), (.impulse, _), (.gesture, _), (.momentum, _): true
        }
    }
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

    var live: CanvasViewport { motion?.dragging.flatMap { drag in drag.origin == viewport ? shown(drag.preview, by: drag.source) : nil } ?? viewport.settled }

    // --- [PLACEMENT]

    private func worldStep(in position: CanvasViewport) -> CGFloat? { snapping.worldStep(in: position, grid: style.grid) }
    private func snapped(_ position: CanvasViewport) -> CanvasViewport { worldStep(in: position).map { position.snapped(to: $0, within: extent.region) } ?? position }
    private func shown(_ position: CanvasViewport, by source: CanvasGesture.Source) -> CanvasViewport { source == .transform ? position : snapped(position) }

    private func stepped(from origin: CanvasViewport, toward target: CanvasViewport) -> CanvasViewport {
        let reached = worldStep(in: origin).map { origin.advanced(toward: target, covering: $0) } ?? target
        return snapped(reached.constrained(to: extent.region)).keepingFit(of: origin)
    }

    private func moving(to target: CanvasViewport, with next: CanvasMotion? = nil) -> Self {
        let departing = motion?.dragging?.source
        var moved = self
        moved.displaced.formUnion(departing.flatMap { $0 == next?.dragging?.source ? nil : [$0] } ?? [])
        (moved.viewport, moved.motion) = (target, next)
        return moved
    }

    // --- [GESTURES]

    func beginning(_ input: CanvasGesture, displayed: @autoclosure () -> CanvasViewport? = nil) -> Self? {
        let transforms = input.source == .transform
        let enabled = transforms ? !navigation.isDisjoint(with: [.magnify, .rotate]) : navigation.contains(.pan)
        switch motion?.dragging {
        case _ where !enabled || displaced.contains(input.source): return nil
        case let held? where !transforms || held.source == .transform: return nil
        case let held:
            let start = held?.origin == viewport ? displayed() ?? live : live
            let drag = CanvasDrag(input.source, from: start, within: extent)
            return moving(to: drag.origin, with: .dragging(drag.tracking(input, within: extent)))
        }
    }

    func tracking(_ input: CanvasGesture) -> Self? {
        motion?.dragging.flatMap { drag in drag.source == input.source ? moving(to: viewport, with: .dragging(drag.tracking(input, within: extent))) : nil }
    }

    func finishing(_ input: CanvasGesture) -> Self? {
        switch motion?.dragging {
        case let drag? where drag.source == input.source:
            let isOwned = drag.origin == viewport && !navigation.isEmpty
            let final = drag.tracking(input, within: extent)
            let launch = isOwned && spring != nil ? final.launch(on: input, within: style.touchReleaseWindow) : nil
            let coast = launch.flatMap { launch in CanvasInertia(from: final.preview, velocity: launch.velocity, within: extent, style: style).map { (course: $0, since: launch.time) } }
            let applied = shown(coast == nil ? final.preview.constrained(to: extent.region) : final.preview, by: input.source)
            return moving(to: isOwned ? applied : viewport, with: coast.map { .flying(CanvasFlight(course: .coast($0.course), since: $0.since, applied: applied)) })
        case .some, nil: return nil
        }
    }

    func ending(_ source: CanvasGesture.Source) -> Self {
        var next = motion?.dragging?.source == source ? cancelled : self
        next.displaced.remove(source)
        return next
    }

    // --- [WHEEL]

    var releasingWheel: Self? { motion?.scrolling.map { _ in moving(to: viewport) } }

    func scrolling(_ sample: WheelEvent, from onset: WheelEvent, at anchor: CGPoint) -> Self? {
        let policy = style.wheelPolicy
        let started = CanvasScroll(mode: CanvasWheelMode(onset, at: anchor, policy: policy), policy: policy, position: viewport.settled, applied: viewport.settled)
        let next = scrolled(started, by: sample)
        let captures = policy.capturesPanAtEdges ?? (extent.rubberBand != nil)
        let capturesEdge = captures && started.mode == .pan && !sample.timing.phase.contains(.cancelled) && sample.points(lineSize: policy.panPointsPerLine) != .zero
        let admits = motion?.dragging == nil && navigation.isSuperset(of: started.navigation) && (next.position != viewport.settled || capturesEdge)
        let sequence = sample.timing.stage == .impulse ? motion?.scrolling : next
        return admits ? moving(to: next.applied, with: sequence.map(CanvasMotion.scrolling)) : nil
    }

    func scrolling(_ sample: WheelEvent) -> Self? {
        motion?.scrolling.map { held in
            let next = scrolled(held, by: sample)
            return moving(to: next.applied == viewport.settled ? viewport : next.applied, with: held.continues(after: sample.timing.stage) ? .scrolling(next) : nil)
        }
    }

    private func scrolled(_ scroll: CanvasScroll, by sample: WheelEvent) -> CanvasScroll {
        let current = viewport.settled
        let origin = scroll.applied == current ? scroll.position : current
        let target = scroll.mode.applying(sample, to: origin, policy: scroll.policy)
        let isStep = scroll.mode == .pan && sample.unit == .lines && sample.timing.stage == .impulse
        let position = isStep ? stepped(from: origin, toward: target) : target.constrained(to: extent.region).keepingFit(of: origin)
        var next = scroll
        (next.position, next.applied) = (position, position == origin ? current : scroll.mode == .pan ? snapped(position) : position)
        return next
    }

    // --- [COMMANDS]

    var homing: Self? {
        let current = viewport.settled
        let whole = extent.content.flatMap { current.fitted(to: $0, policy: extent.fit) } ?? current.centering(on: .zero, scale: 1)
        let centered = current.centering(on: extent.content.map { CGPoint(x: $0.midX, y: $0.midY) } ?? .zero)
        let target = (navigation.contains(.magnify) ? whole : navigation.contains(.pan) ? centered : current).constrained(to: extent.region)
        return target == current ? nil : moving(to: target)
    }

    func target(for action: CanvasZoomAction, at anchor: CGPoint? = nil) -> CanvasViewport? {
        let current = viewport.destination ?? live
        let target = action.applying(to: current, within: extent, step: style.zoomStepFactor, anchor: anchor)
        return action.isAvailable(in: navigation) && target != current ? target : nil
    }

    func zooming(_ action: CanvasZoomAction?, at anchor: CGPoint? = nil) -> Self? { action.flatMap { target(for: $0, at: anchor) }.map { flying(to: $0) } }

    func magnifying(at anchor: CGPoint, onto subject: CGRect?) -> Self? {
        let target = live.magnifying(at: anchor, onto: subject, within: extent, style: style)
        return navigation.contains(.magnify) && target != live ? flying(to: target) : nil
    }

    func panning(toward edge: SwiftUI.Edge, by step: CGSize, multiplier: CGFloat = 1) -> Self? {
        let (current, direction) = (viewport.settled, edge.outwardNormal)
        let travel = CGSize(width: -direction.dx * step.width * multiplier, height: -direction.dy * step.height * multiplier)
        let target = stepped(from: current, toward: current.translated(by: travel))
        return navigation.contains(.pan) && target != current ? moving(to: target) : nil
    }

    // --- [FLIGHT]

    private var following: Self? { viewport.destination.map { flying(to: $0.constrained(to: extent.region)) } }

    var advancing: Self? {
        motion?.flying.map { flight in
            let (position, isUnderway) = flight.reading(at: time)
            let next =
                switch flight.course {
                case .coast: snapped(isUnderway ? position : position.constrained(to: extent.region))
                case .glide(let glide): isUnderway ? position.constrained(to: extent.region).flying(to: glide.target) : position
                }
            let released = moving(to: viewport)
            let advanced = moving(to: next, with: isUnderway ? .flying(CanvasFlight(course: flight.course, since: flight.since, applied: next)) : nil)
            return spring != nil && flight.applied == viewport ? advanced : released.following ?? released
        }
    }

    var landing: Self? { motion?.flying.map { flight in moving(to: flight.applied == viewport ? viewport.destination ?? viewport.constrained(to: extent.region) : viewport) } }

    private func flying(to target: CanvasViewport) -> Self {
        let start = live
        let glide = spring.flatMap { spring in CanvasGlide(from: start, to: target, zoomVelocity: motion?.flying?.zoomVelocity(at: time) ?? 0, spring: spring) }
        let departing = glide == nil ? target : start.flying(to: target)
        return moving(to: departing, with: glide.map { .flying(CanvasFlight(course: .glide($0), since: time, applied: departing)) })
    }

    // --- [INTERRUPTION]

    var cancelled: Self {
        let rest =
            switch motion {
            case .dragging(let drag)? where drag.origin == viewport: viewport.constrained(to: extent.region)
            case .flying(let flight)? where flight.applied == viewport: flight.course.is(\.glide) ? viewport.settled : viewport.constrained(to: extent.region)
            case .dragging?, .flying?, .scrolling?, nil: viewport
            }
        let halted = moving(to: rest)
        return halted.following ?? halted
    }

    var interrupted: Self? { motion.flatMap { motion in motion.is(\.scrolling) ? nil : cancelled } }
    var reconciled: Self? {
        switch motion {
        case .dragging(let drag)? where drag.origin == viewport: nil
        case .flying(let flight)? where flight.applied == viewport: nil
        case .dragging?, .flying?: moving(to: viewport).cancelled
        case .scrolling?, nil: following
        }
    }
}
