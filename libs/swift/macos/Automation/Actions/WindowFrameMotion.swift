import AppKit
@unsafe @preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Host
import QuartzCore
import struct SwiftUI.UnitCurve

// --- [CONSTANTS] -----------------------------------------------------------------------

let windowFrameMotionDuration: Duration = .milliseconds(300)

// --- [MODELS] --------------------------------------------------------------------------

struct WindowFrameMotion {
    // --- [CONSTRAINTS]

    private enum Constraint {
        case free
        case axes(width: Bool, height: Bool)
        case aspectRatio(CGFloat)

        func anticipatedSize(for size: CGSize, from before: CGSize) -> CGSize {
            switch self {
                case .free: size
                case .axes(let width, let height): CGSize(width: width ? before.width : size.width, height: height ? before.height : size.height)
                case .aspectRatio(let ratio):
                    if abs(size.width - before.width) <= frameTolerance {
                        CGSize(width: size.height * ratio, height: size.height)
                    } else if abs(size.height - before.height) <= frameTolerance || size.width / size.height < ratio {
                        CGSize(width: size.width, height: size.width / ratio)
                    } else {
                        CGSize(width: size.height * ratio, height: size.height)
                    }
            }
        }

        static func observing(_ actual: CGSize, after requested: CGSize, from previous: CGSize) -> Self {
            let differs = abs(actual.width - requested.width) > frameTolerance || abs(actual.height - requested.height) > frameTolerance
            let changed = abs(actual.width - previous.width) > frameTolerance || abs(actual.height - previous.height) > frameTolerance
            let ratio = actual.width / actual.height
            if differs, changed, abs(ratio * previous.height - previous.width) <= frameTolerance {
                return .aspectRatio(ratio)
            }
            let width = Self.blocked(actual.width, requested: requested.width, previous: previous.width)
            let height = Self.blocked(actual.height, requested: requested.height, previous: previous.height)
            return width || height ? .axes(width: width, height: height) : .free
        }

        private static func blocked(_ actual: CGFloat, requested: CGFloat, previous: CGFloat) -> Bool {
            abs(actual - requested) > frameTolerance && abs(actual - previous) <= frameTolerance
        }
    }

    // --- [INTERPOLATION]

    private let start: CGRect
    private let destination: WindowHistory.Placement
    private let movable: Bool
    private let resizable: Bool
    private var constraint: Constraint = .free
    private var observed: CGRect

    init(from start: CGRect, to destination: WindowHistory.Placement, on element: AXUIElement) throws(ApplicationFailure) {
        self.start = start
        self.destination = destination
        let sizing = start.size != destination.frame.size
        let resizable = sizing ? try element.settable(.size) : false
        let movable = try element.settable(.position)
        let goal = sizing && !resizable ? destination.arrangement?.frame(accepting: start.size) : destination.frame
        guard let goal else {
            throw ApplicationFailure(subject: "\(NSAccessibility.Attribute.size.rawValue) of \(element.name)", reason: .refused)
        }
        guard movable || goal.origin == start.origin else {
            throw ApplicationFailure(subject: "\(NSAccessibility.Attribute.position.rawValue) of \(element.name)", reason: .refused)
        }
        self.movable = movable
        self.resizable = resizable
        observed = start
    }

    mutating func advance(
        _ progress: CGFloat,
        on element: AXUIElement,
        in workAreas: [Display.WorkArea],
        until deadline: ContinuousClock.Instant,
    ) throws(ApplicationFailure) {
        let target = destination.frame
        let mix = { (start: CGFloat, end: CGFloat) in start + (end - start) * progress }
        let requested = CGRect(
            x: mix(start.minX, target.minX),
            y: mix(start.minY, target.minY),
            width: mix(start.width, target.width),
            height: mix(start.height, target.height),
        )
        let bounds = workAreas.first { area in area.usableBounds.contains(start) && area.usableBounds.contains(target) }?.usableBounds
        let arrangement = destination.arrangement
        let visible = { (frame: CGRect) -> Bool in DesktopGeometry.greatestOverlap(with: frame, in: workAreas, bounds: \.bounds) != nil }
        let fitted = { (size: CGSize) -> CGRect in
            let origin =
                if let arrangement, let ideal = arrangement.frame(accepting: requested.size), let accepted = arrangement.frame(accepting: size) {
                    CGPoint(x: requested.minX + accepted.minX - ideal.minX, y: requested.minY + accepted.minY - ideal.minY)
                } else {
                    requested.origin
                }
            let frame = CGRect(origin: origin, size: size)
            if let bounds, let fit = WindowArrangement.resolve(.sized(.current, at: .global(origin), alignment: .zero), in: bounds, currentFrame: frame, constraint: .fixed) {
                return fit.frame
            }
            return frame
        }
        let resizing = resizable && (abs(requested.width - observed.width) > frameTolerance || abs(requested.height - observed.height) > frameTolerance)
        let predicted = fitted(resizing ? constraint.anticipatedSize(for: requested.size, from: observed.size) : observed.size)
        guard visible(predicted) else { return }
        if movable, resizing, ActionStep.movesBeforeResizing(observed, to: predicted, in: workAreas) {
            let previous = observed.origin
            try move(toward: predicted, on: element, until: deadline)
            if observed.origin == previous { return }
        }
        if resizing {
            let previous = observed.size
            if try write(.size, AXValue.encode(requested.size), toward: requested, on: element, until: deadline) {
                constraint = .observing(observed.size, after: requested.size, from: previous)
            }
        }
        let accepted = fitted(observed.size)
        if movable, visible(accepted) {
            try move(toward: accepted, on: element, until: deadline)
        }
    }

    // --- [FRAME_WRITES]

    private mutating func move(toward frame: CGRect, on element: AXUIElement, until deadline: ContinuousClock.Instant) throws(ApplicationFailure) {
        guard abs(frame.minX - observed.minX) > frameTolerance || abs(frame.minY - observed.minY) > frameTolerance else { return }
        try write(.position, AXValue.encode(frame.origin), toward: frame, on: element, until: deadline)
    }

    @discardableResult
    private mutating func write(
        _ attribute: NSAccessibility.Attribute,
        _ value: AXValue?,
        toward frame: CGRect,
        on element: AXUIElement,
        until deadline: ContinuousClock.Instant,
    ) throws(ApplicationFailure) -> Bool {
        if Task.isCancelled { throw ApplicationFailure(subject: "frame of \(element.name)", reason: .cancelled) }
        guard WindowFrameTiming.permitsMotion, ContinuousClock.now < deadline else { return false }
        guard let value else { throw ApplicationFailure(subject: attribute.rawValue, reason: .invalidValue(.rect(frame))) }
        let applied = Result { () throws(ApplicationFailure) in try element.writeFrameAttribute(attribute, value: value) }
        let read = Result { () throws(ApplicationFailure) -> CGRect in
            let frame = try element.frame
            guard let frame, frame.size.width > 0, frame.size.height > 0, DesktopGeometry.isUsable(frame) else {
                throw ApplicationFailure(subject: "frame of \(element.name)", reason: .readBack(frame.map(AttributeValue.Scalar.rect)))
            }
            return frame
        }
        switch (applied, read) {
            case (.success, .success(let accepted)):
                observed = accepted
                return true
            case (.failure(let error), .failure(let failure)): throw ApplicationFailure(subject: "frame of \(element.name)", reason: .attempts([error, failure]))
            case (.failure(let error), .success), (.success, .failure(let error)): throw error
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
final class WindowFrameTiming: NSObject {
    // --- [STATE]

    private let started: ContinuousClock.Instant
    private let ticks: AsyncStream<CGFloat>.Continuation
    private var link: CADisplayLink?

    nonisolated static var permitsMotion: Bool {
        let workspace = NSWorkspace.shared
        return !workspace.accessibilityDisplayShouldReduceMotion && !workspace.isVoiceOverEnabled && !workspace.isSwitchControlEnabled
    }

    // --- [LIFECYCLE]

    static func start(on display: Display.WorkArea, at started: ContinuousClock.Instant, feeding ticks: AsyncStream<CGFloat>.Continuation) -> WindowFrameTiming? {
        guard !Task.isCancelled, permitsMotion, ContinuousClock.now < started + windowFrameMotionDuration,
            let screen = NSScreen.screens.first(where: { screen in screen.cgDirectDisplayID == display.id }),
            let area = Display.WorkArea(screen: screen), area.bounds == display.bounds, area.usableBounds == display.usableBounds
        else {
            ticks.finish()
            return nil
        }
        let timing = Self(started: started, ticks: ticks)
        let link = screen.displayLink(target: timing, selector: #selector(update(_:)))
        timing.link = link
        link.add(to: .main, forMode: .common)
        return timing
    }

    private init(started: ContinuousClock.Instant, ticks: AsyncStream<CGFloat>.Continuation) {
        self.started = started
        self.ticks = ticks
        super.init()
    }

    func stop() {
        link.take()?.invalidate()
        ticks.finish()
    }

    @objc private func update(_: CADisplayLink) {
        let fraction = started.duration(to: .now) / windowFrameMotionDuration
        guard Self.permitsMotion, fraction < 1 else {
            stop()
            return
        }
        if case .terminated = ticks.yield(CGFloat(UnitCurve.easeOut.value(at: fraction))) { stop() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AXUIElement {
    func writeFrameAttribute(_ attribute: NSAccessibility.Attribute, value: CFTypeRef) throws(ApplicationFailure) {
        let answer = AXUIElementSetAttributeValue(self, attribute.rawValue as CFString, value)
        guard answer == .success else {
            throw ApplicationFailure(answer, subject: "\(attribute.rawValue) of \(name)", process: process, call: .action)
        }
    }
}
