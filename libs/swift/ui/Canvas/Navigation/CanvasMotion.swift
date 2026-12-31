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
}

enum CanvasGesture: Equatable {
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
    let base: CanvasViewport
    private(set) var preview: CanvasViewport
    private var factor: CGFloat = 1
    private var turn = Angle.zero
    private var pivot: CGPoint?
    private var touch: (velocity: CGVector, timestamp: TimeInterval)?

    init(_ source: CanvasGesture.Source, from origin: CanvasViewport, within extent: CanvasExtent) {
        self.source = source
        self.origin = origin
        base = origin.removingRubberBand(extent.rubberBand, within: extent.region)
        preview = origin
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

    func launch(on input: CanvasGesture, within window: Duration) -> (velocity: CGVector, time: TimeInterval)? {
        switch input {
        case .pan(_, _, let velocity, let time):
            let span = max(.zero, window) / .seconds(1)
            let recent = touch.flatMap { (0...span).contains(time - $0.timestamp) ? $0.velocity : nil }
            return (recent ?? velocity.finiteOrZero, time)
        case .transform: return nil
        }
    }
}

struct CanvasFlight {
    @CasePathable @dynamicMemberLookup enum Course {
        case coast(CanvasInertia)
        case glide(CanvasGlide)
    }

    let course: Course
    let since: TimeInterval
    var applied: CanvasViewport

    func zoomVelocity(at time: TimeInterval) -> Double { course.glide?.zoomVelocity(at: max(0, time - since)) ?? 0 }

    func reading(at time: TimeInterval) -> (viewport: CanvasViewport, isUnderway: Bool) {
        let elapsed = max(0, time - since)
        return switch course {
        case .coast(let coast): (coast.viewport(at: elapsed), elapsed < coast.duration)
        case .glide(let glide): (glide.viewport(at: elapsed), elapsed < glide.duration)
        }
    }
}

struct CanvasGlide: Equatable, Sendable {
    private static let settledShare = 1e-4

    let start: CanvasViewport
    let target: CanvasViewport
    let duration: TimeInterval
    private let spring: Spring
    private let launch: Double
    private let zoom: Double
    private let turn: Double
    private let pivot: CGPoint?

    init?(from start: CanvasViewport, to target: CanvasViewport, zoomVelocity: Double = 0, spring: Spring = .snappy) {
        let zoom = Double(log(target.scale / start.scale))
        let turn = (target.rotation.radians - start.rotation.radians).remainder(dividingBy: 2 * .pi)
        let launch = abs(zoom) > 1e-6 && zoomVelocity.isFinite ? zoomVelocity / zoom : 0
        let duration = spring.settlingDuration(target: 1, initialVelocity: launch, epsilon: Self.settledShare)
        switch duration {
        case 0... where start != target && duration.isFinite && duration > 0:
            self.start = start
            self.target = target
            self.duration = duration
            self.spring = spring
            self.launch = launch
            self.zoom = zoom
            self.turn = turn
            pivot = Self.pivot(from: start.offset, to: target.offset, by: Self.motion(scale: target.scale / start.scale, turn: turn))
        default: return nil
        }
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        switch elapsed {
        case ..<duration:
            let share = spring.value(target: 1, initialVelocity: launch, time: max(0, elapsed))
            let growth = CGFloat(exp(zoom * share))
            let scale = (start.scale * growth)[within: start.scaleRange]
            let anchor = pivot ?? start.offset
            let turned = CGPoint(x: start.offset.x - anchor.x, y: start.offset.y - anchor.y).applying(Self.motion(scale: scale / start.scale, turn: turn * share))
            let travelled = pivot == nil ? CGFloat(share) : 0
            let drift = CGVector(dx: (target.offset.x - start.offset.x) * travelled, dy: (target.offset.y - start.offset.y) * travelled)
            let offset = CGPoint(x: anchor.x + turned.x + drift.dx, y: anchor.y + turned.y + drift.dy)
            return start.replacing(offset: offset, scale: scale, rotation: start.rotation + .radians(turn * share), followsFit: false) ?? target
        default: return target
        }
    }

    func zoomVelocity(at elapsed: TimeInterval) -> Double { elapsed < duration ? zoom * spring.velocity(target: 1, initialVelocity: launch, time: max(0, elapsed)) : 0 }

    private static func motion(scale: CGFloat, turn: Double) -> CGAffineTransform { CGAffineTransform(rotationAngle: turn).scaledBy(x: scale, y: scale) }

    private static func pivot(from start: CGPoint, to end: CGPoint, by motion: CGAffineTransform) -> CGPoint? {
        let moved = start.applying(motion)
        let (across, along) = (1 - motion.a, -motion.b)
        let determinant = across * across + along * along
        let travel = CGVector(dx: end.x - moved.x, dy: end.y - moved.y)
        return determinant > 1e-12 ? CGPoint(x: (travel.dx * across + travel.dy * along) / determinant, y: (travel.dy * across - travel.dx * along) / determinant) : nil
    }
}

struct CanvasInertia {
    private struct Edge {
        let boundary: CGFloat
        let arrival: TimeInterval
        let settle: ResidualScrollCurve?

        init?(along axis: Axis, from viewport: CanvasViewport, velocity: CGVector, coast: CanvasCoast, within extent: CanvasExtent) {
            let limits = viewport.offsetLimits(for: extent.region).map { limits in axis == .horizontal ? limits.x : limits.y }
            let (start, speed, dimension) = axis == .horizontal ? (viewport.offset.x, velocity.dx, viewport.viewportSize.width) : (viewport.offset.y, velocity.dy, viewport.viewportSize.height)
            let epsilon = 0.5 / viewport.backingScale
            let nearest = limits.map { limits in start[within: limits] } ?? start
            let residual = start - nearest
            switch (limits, extent.rubberBand) {
            case (nil, _): return nil
            case (let limits?, let band) where residual == 0:
                boundary = speed > 0 ? limits.upperBound : limits.lowerBound
                switch coast.arrival(at: boundary - start, along: axis) {
                case let contact?:
                    arrival = contact.time
                    settle = band.map { _ in ResidualScrollCurve(delta: 0, restEpsilon: epsilon, initialVelocity: contact.velocity) }
                case nil: return nil
                }
            case (.some, let band):
                boundary = nearest
                arrival = 0
                settle = band.map { band in
                    let slope = band.derivative(at: band.inverseOffset(for: residual, dimension: dimension), dimension: dimension)
                    return ResidualScrollCurve(delta: residual, restEpsilon: epsilon, initialVelocity: slope * speed)
                }
            }
        }

        var end: TimeInterval { arrival + (settle?.restDuration ?? 0) }

        func position(at elapsed: TimeInterval, coasting: CGFloat) -> CGFloat { elapsed < arrival ? coasting : boundary + (settle?.residual(at: elapsed - arrival) ?? 0) }
    }

    private let origin: CanvasViewport
    private let coast: CanvasCoast
    private let horizontal: Edge?
    private let vertical: Edge?
    let duration: TimeInterval

    init?(from viewport: CanvasViewport, velocity: CGVector, within extent: CanvasExtent, style: CanvasStyle) {
        let speed = velocity.finiteOrZero
        let coast = CanvasCoast(initialVelocity: speed, curve: style.deceleration, stopThreshold: style.coastStopThreshold)
        let horizontal = Edge(along: .horizontal, from: viewport, velocity: speed, coast: coast, within: extent)
        let vertical = Edge(along: .vertical, from: viewport, velocity: speed, coast: coast, within: extent)
        let duration = max(horizontal?.end ?? (speed.dx == 0 ? 0 : coast.duration), vertical?.end ?? (speed.dy == 0 ? 0 : coast.duration))
        switch duration {
        case 0... where duration.isFinite && duration > 0:
            origin = viewport
            self.coast = coast
            self.horizontal = horizontal
            self.vertical = vertical
            self.duration = duration
        default: return nil
        }
    }

    func viewport(at elapsed: TimeInterval) -> CanvasViewport {
        let delta = coast.displacement(at: elapsed)
        let x = horizontal?.position(at: elapsed, coasting: origin.offset.x + delta.width)
        let y = vertical?.position(at: elapsed, coasting: origin.offset.y + delta.height)
        return origin.translated(by: CGSize(width: x.map { $0 - origin.offset.x } ?? delta.width, height: y.map { $0 - origin.offset.y } ?? delta.height))
    }
}

struct CanvasCoast: Equatable, Sendable {
    private let initialVelocity: CGVector
    private let curve: DecelerationCurve
    let duration: TimeInterval

    init(initialVelocity: CGVector, curve: DecelerationCurve = .init(), stopThreshold: Double = CanvasStyle.standard.coastStopThreshold) {
        let vector = initialVelocity.finiteOrZero
        self.initialVelocity = vector
        self.curve = curve
        duration = curve.duration(initialVelocity: hypot(vector.dx, vector.dy), stopThreshold: stopThreshold)
    }

    func displacement(at elapsed: TimeInterval) -> CGSize {
        let time = elapsed.isNaN ? 0 : min(duration, max(0, elapsed))
        return CGSize(width: curve.displacement(initialVelocity.dx, at: time), height: curve.displacement(initialVelocity.dy, at: time))
    }

    func arrival(at displacement: Double, along axis: Axis) -> (time: Double, velocity: Double)? {
        let contact = curve.arrival(at: displacement, initialVelocity: axis == .horizontal ? initialVelocity.dx : initialVelocity.dy)
        return contact.flatMap { $0.time < duration ? $0 : nil }
    }
}
