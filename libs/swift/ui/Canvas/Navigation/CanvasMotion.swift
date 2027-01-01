internal import CasePaths
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup enum CanvasMotion {
    case dragging(CanvasDrag)
    case scrolling(CanvasScroll)
    case flying(CanvasFlight)

    var applied: CanvasViewport {
        switch self {
        case .dragging(let drag): drag.origin
        case .scrolling(let scroll): scroll.applied
        case .flying(let flight): flight.applied
        }
    }
}

enum CanvasGesture {
    enum Source: Hashable {
        case pointer
        case touch
        case transform
    }

    case pan(Source, CGSize, CGVector, TimeInterval)
    case transform(CGFloat?, Angle?, CGPoint?)

    var source: Source {
        switch self {
        case .pan(let source, _, _, _): source
        case .transform: .transform
        }
    }
}

struct CanvasDrag {
    let source: CanvasGesture.Source
    let origin: CanvasViewport
    private let base: CanvasViewport
    private(set) var preview: CanvasViewport
    private var factor: CGFloat = 1
    private var turn = Angle.zero
    private var pivot: CGPoint?
    private var touch: (velocity: CGVector, timestamp: TimeInterval)?

    init(_ source: CanvasGesture.Source, from start: CanvasViewport, owning origin: CanvasViewport, within extent: CanvasExtent) {
        self.source = source
        self.origin = origin
        base = start.removingRubberBand(extent.rubberBand, within: extent.region)
        preview = start
    }

    func tracking(_ input: CanvasGesture, within extent: CanvasExtent) -> Self {
        var next = self
        let moved: CanvasViewport
        switch input {
        case .pan(let source, let translation, let velocity, let timestamp):
            let speed = velocity.finiteOrZero
            next.touch = source == .touch && speed != .zero ? (speed, timestamp) : touch
            moved = base.translated(by: translation)
        case .transform(let factor, let turn, let start):
            next.factor = factor.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? self.factor
            next.turn = turn.flatMap { $0.radians.isFinite ? $0 : nil } ?? self.turn
            next.pivot = pivot ?? start.flatMap { $0.isFinite ? $0 : nil }
            moved = base.transformed(anchoredAt: next.pivot ?? base.center, by: next.factor, rotation: next.turn)
        }
        next.preview = moved.constrained(to: extent.region, rubberBand: extent.rubberBand)
        return next
    }

    func coasting(after input: CanvasGesture, within extent: CanvasExtent, style: CanvasStyle) -> (course: CanvasCoast, since: TimeInterval)? {
        switch input {
        case .pan(_, _, let velocity, let time):
            let span = max(.zero, style.touchReleaseWindow) / .seconds(1)
            let recent = touch.flatMap { (0...span).contains(time - $0.timestamp) ? $0.velocity : nil }
            let coast = CanvasCoast(initialVelocity: recent ?? velocity, curve: style.deceleration, stopThreshold: style.coastStopThreshold, from: preview, within: extent)
            return coast.duration.isFinite && coast.duration > 0 ? (coast, time) : nil
        case .transform: return nil
        }
    }
}

struct CanvasFlight {
    @CasePathable @dynamicMemberLookup enum Course {
        case coast(CanvasCoast)
        case glide(CanvasGlide)
    }

    let course: Course
    let since: TimeInterval
    let applied: CanvasViewport

    func zoomVelocity(at time: TimeInterval) -> Double { course.glide?.zoomVelocity(at: time - since) ?? 0 }

    func reading(at time: TimeInterval) -> (viewport: CanvasViewport, isUnderway: Bool) {
        let elapsed = max(0, time - since)
        return switch course {
        case .coast(let coast): (coast.viewport(at: elapsed), elapsed < coast.duration)
        case .glide(let glide): (glide.viewport(at: elapsed), elapsed < glide.duration)
        }
    }
}

struct CanvasGlide: Sendable {
    let start: CanvasViewport
    let target: CanvasViewport
    let duration: TimeInterval
    private let spring: Spring
    private let launch: Double
    private let startLog: Double
    private let zoom: Double
    private let turn: Double
    private let pivot: CGPoint?

    init?(from start: CanvasViewport, to target: CanvasViewport, zoomVelocity: Double = 0, spring: Spring = .snappy) {
        (self.start, self.target, self.spring) = (start, target, spring)
        startLog = log(Double(start.scale))
        let ratio = Double(target.scale / start.scale)
        zoom = ratio.isNormal ? log(ratio) : log(Double(target.scale)) - startLog
        turn = (target.rotation.radians - start.rotation.radians).remainder(dividingBy: 2 * .pi)
        let velocity = zoom == 0 ? 0 : zoomVelocity / zoom
        launch = velocity.isFinite ? velocity : 0
        let pan = hypot(target.offset.x - start.offset.x, target.offset.y - start.offset.y)
        let radius = hypot(start.viewportSize.width, start.viewportSize.height)
        let angularTravel = hypot(zoom, turn)
        let travel = Double(pan) + Double(radius) * angularTravel
        let epsilon = max(Double.ulpOfOne, 0.5 / max(1, travel * Double(start.backingScale)))
        duration = spring.settlingDuration(target: 1, initialVelocity: launch, epsilon: epsilon)
        switch duration {
        case let duration where start != target && duration.isFinite && duration > 0:
            let (larger, smaller, angle) = target.scale > start.scale ? (target, start, -turn) : (start, target, turn)
            pivot = angularTravel == 0 ? nil : Self.pivot(from: larger, to: smaller, turn: angle)
        default: return nil
        }
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        switch elapsed {
        case ...0: return start
        case ..<duration:
            let share = spring.value(target: 1, initialVelocity: launch, time: elapsed)
            let scale = zoom == 0 ? start.scale : CGFloat(exp(startLog.addingProduct(zoom, share)))[within: start.scaleRange]
            let offset: CGPoint
            switch pivot {
            case let anchor?:
                let (basis, progress) = target.scale > start.scale ? (target, share - 1) : (start, share)
                offset = basis.transformedOffset(anchoredAt: anchor, scale: scale, turn: turn * progress)
            case nil:
                let pan = start.offset.animatableData.interpolated(towards: target.offset.animatableData, amount: share)
                offset = CGPoint(x: pan.first, y: pan.second)
            }
            return start.replacing(offset: offset, scale: scale, rotation: start.rotation + .radians(turn * share), followsFit: false) ?? target
        default: return target
        }
    }

    func zoomVelocity(at elapsed: TimeInterval) -> Double { elapsed < duration ? zoom * spring.motionSample(from: 0, to: 1, velocity: launch, at: elapsed).velocity : 0 }

    private static func pivot(from larger: CanvasViewport, to smaller: CanvasViewport, turn: Double) -> CGPoint? {
        let moved = larger.transformedOffset(anchoredAt: .zero, scale: smaller.scale, turn: turn)
        let ratio = smaller.scale / larger.scale
        let sine = CGFloat(sin(turn / 2))
        let across = (larger.scale - smaller.scale) / larger.scale + ratio * (2 * sine * sine)
        let along = -ratio * CGFloat(sin(turn))
        let length = hypot(across, along)
        let (x, y) = (across / length, along / length)
        let (dx, dy) = (smaller.offset.x - moved.x, smaller.offset.y - moved.y)
        let point = CGPoint(x: (dx * x + dy * y) / length, y: (dy * x - dx * y) / length)
        return point.isFinite ? point : nil
    }
}

struct CanvasCoast: Equatable, Sendable {
    private struct Edge: Equatable, Sendable {
        let boundary: Double
        let arrival: TimeInterval
        let settle: ResidualScrollCurve?

        var end: TimeInterval { arrival + (settle?.restDuration ?? 0) }

        func position(at elapsed: TimeInterval) -> CGFloat? { elapsed < arrival ? nil : boundary + (settle?.residual(at: elapsed - arrival) ?? 0) }
    }

    private let origin: CanvasViewport
    private let initialVelocity: CGVector
    private let curve: DecelerationCurve
    private let freeDuration: TimeInterval
    private var horizontal: Edge?
    private var vertical: Edge?

    var duration: TimeInterval { max(horizontal?.end ?? (initialVelocity.dx == 0 ? 0 : freeDuration), vertical?.end ?? (initialVelocity.dy == 0 ? 0 : freeDuration)) }

    init(
        initialVelocity: CGVector, curve: DecelerationCurve = .init(), stopThreshold: Double = DecelerationCurve.defaultStopThreshold, from origin: CanvasViewport = CanvasViewport(),
        within extent: CanvasExtent = CanvasExtent()
    ) {
        self.origin = origin
        self.initialVelocity = initialVelocity.finiteOrZero
        self.curve = curve
        freeDuration = curve.duration(initialVelocity: self.initialVelocity, stopThreshold: stopThreshold)
        let limits = origin.offsetLimits(for: extent.region)
        let band = extent.rubberBand
        let epsilon: Double = 0.5 / origin.backingScale
        func edge(_ axis: Axis, at start: Double, within range: ClosedRange<Double>, dimension: Double) -> Edge? {
            let speed: Double = axis == .horizontal ? self.initialVelocity.dx : self.initialVelocity.dy
            let nearest = start[within: range]
            let residual = start - nearest
            let boundary = residual != 0 ? nearest : speed > 0 ? range.upperBound : range.lowerBound
            let hit = residual == 0 ? arrival(at: boundary - start, along: axis) : (time: 0, velocity: speed * (band?.derivative(atOffset: residual, dimension: dimension) ?? 0))
            return hit.map { contact in
                let settle = band.map { _ in ResidualScrollCurve(delta: residual, restEpsilon: epsilon, initialVelocity: contact.velocity) }
                return Edge(boundary: boundary, arrival: contact.time, settle: settle)
            }
        }
        horizontal = limits.flatMap { edge(.horizontal, at: origin.offset.x, within: $0.x, dimension: origin.viewportSize.width) }
        vertical = limits.flatMap { edge(.vertical, at: origin.offset.y, within: $0.y, dimension: origin.viewportSize.height) }
    }

    func displacement(at elapsed: TimeInterval) -> CGSize { curve.displacement(initialVelocity, at: min(freeDuration, max(0, elapsed))) }

    func arrival(at displacement: Double, along axis: Axis) -> (time: Double, velocity: Double)? {
        let velocity: Double = axis == .horizontal ? initialVelocity.dx : initialVelocity.dy
        return abs(displacement) < abs(curve.displacement(velocity, at: freeDuration)) ? curve.arrival(at: displacement, initialVelocity: velocity) : nil
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        let delta = displacement(at: elapsed)
        let position = CGPoint(x: horizontal?.position(at: elapsed) ?? origin.offset.x + delta.width, y: vertical?.position(at: elapsed) ?? origin.offset.y + delta.height)
        return position == origin.offset ? origin : origin.replacing(offset: position, followsFit: false) ?? origin
    }
}
