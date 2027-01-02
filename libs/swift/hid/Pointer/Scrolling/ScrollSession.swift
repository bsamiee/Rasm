public import CoreGraphics
internal import DequeModule
internal import Encoding
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ScrollSession: Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Channel: Equatable, Sendable {
        public let motion: WheelMotion
        public let smoothing: WheelSmoothing?
        public let direction: WheelEvent.Direction?
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Origin: Equatable, Sendable {
        public let location: CGPoint?
        public let flags: CGEventFlags?

        public static var current: Self { CGEvent(source: nil).map { event in Self(location: event.location, flags: event.flags) } ?? Self() }
    }

    public struct Conversion: Codable, Equatable, Sendable {
        public var isEnabled: Bool
        public var modifiers: UInt64
        public var scale: SIMD2<Double>
        public var threshold: Double
        public var recent: Duration
        public var directionLock: Double
        public var release: Duration
        public var momentum: Duration

        public init(
            isEnabled: Bool = true, modifiers: CGEventFlags, scale: SIMD2<Double> = .one, threshold: Double = 0, recent: Duration = WheelTransfer.Timing().gap, directionLock: Double = 0,
            release: Duration = WheelTransfer.Timing().gap, momentum: Duration = .zero
        ) {
            self.isEnabled = isEnabled
            (self.threshold, self.recent, self.directionLock) = (threshold, recent, directionLock)
            (self.modifiers, self.scale, self.release, self.momentum) = (modifiers.rawValue, scale, release, momentum)
        }

        public func displacement(_ delta: SIMD2<Double>, flags: CGEventFlags) -> SIMD3<Double>? {
            let moved = delta * scale
            return isEnabled && flags.rawValue & modifiers == modifiers && moved.x.isFinite && moved.y.isFinite ? SIMD3(moved.x, -moved.y, 0) : nil
        }
    }

    private struct Track {
        let channel: Channel
        var motion: WheelMotion
        var previous: Duration?

        init(_ channel: Channel) { (self.channel, motion) = (channel, channel.motion) }

        mutating func reset() {
            previous = nil
            motion.cancel()
        }

        mutating func receive(_ count: Int64, at timestamp: Duration, elapsed stated: Duration?) throws(PointerError) -> (steps: Double, points: Double) {
            let elapsed = previous.map { last in timestamp - last }
            previous = timestamp
            switch elapsed {
            case let gap? where gap < .zero:
                motion.cancel()
                return try motion.receive(count, elapsed: nil)
            case let gap?: return try motion.receive(count, elapsed: stated ?? gap)
            case nil: return try motion.receive(count, elapsed: nil)
            }
        }
    }

    struct Window {
        private let capacity: Int
        private var samples: Deque<(time: Duration, distance: SIMD3<Double>)>
        private var lock: (axis: WheelEvent.Axis, until: Duration)?
        private var policy: Conversion?
        private var last: Duration?

        init(capacity: Int) {
            self.capacity = capacity
            samples = Deque(minimumCapacity: capacity)
        }

        mutating func reset() {
            samples.removeAll(keepingCapacity: true)
            (last, lock) = (nil, nil)
        }

        mutating func receive(_ distance: SIMD3<Double>, using conversion: Conversion, at time: Duration) -> SIMD3<Double> {
            let age = last.map { time - $0 }
            let continuous = policy == conversion && age.map { $0 >= .zero && $0 <= conversion.release } == true
            let expired = continuous ? samples.prefix { time - $0.time > conversion.recent }.count : samples.count
            samples.removeFirst(max(expired, samples.count + 1 - capacity))
            samples.append((time, distance))
            (policy, last) = (conversion, time)
            let total = samples.reduce(SIMD3<Double>.zero) { $0 + $1.distance }
            let dominant = WheelEvent.Axis.dominant(in: total)
            let held = continuous ? lock.flatMap { time < $0.until ? $0 : nil } : nil
            let axis = held?.axis ?? dominant
            let amount = total[axis.index]
            switch abs(amount) {
            case ..<conversion.threshold:
                lock = held
                return .zero
            default:
                samples.removeAll(keepingCapacity: true)
                lock = conversion.directionLock > 0 ? held ?? (axis, time + conversion.recent * conversion.directionLock) : nil
                return lock == nil ? total : axis.vector(amount)
            }
        }
    }

    private struct Drag {
        let time: Duration
        let velocity: SIMD3<Double>
        let momentum: Duration

        func release(into synthesis: inout ScrollSynthesis, at timestamp: Duration) throws(PointerError) { try synthesis.beginMomentum(velocity: velocity, at: timestamp, timeConstant: momentum) }
    }

    private struct State {
        let source: CGEventSource
        let deliver: @Sendable (CGEvent) -> Void
        var synthesis: ScrollSynthesis
        var window: Window
        var tracks: [WheelEvent.Axis: Track] = [:]
        var setPaused: (@Sendable (Bool) -> Void)?
        var clock = Duration.zero
        var directEnd: Duration?
        var drag: Drag?
        var origin = Origin()
        var hasBegan = false

        var isPending: Bool { !synthesis.isIdle || directEnd != nil || hasBegan }

        private var phases: (moved: CGEventSource.ScrollPhase, ended: CGEventSource.ScrollPhase, cancelled: CGEventSource.ScrollPhase) {
            switch directEnd {
            case .some: (.direct(hasBegan ? .changed : .began), .direct(.ended), .direct(.cancelled))
            case nil: (.momentum(hasBegan ? .continuous : .begin), .momentum(.end), .cancelMomentum)
            }
        }

        mutating func emit(at target: Duration) throws(PointerError) {
            clock = max(clock, target)
            let distance = try synthesis.advance(to: clock)
            let hasFinished = synthesis.isIdle && (setPaused == nil || directEnd.map { end in clock >= end } != false)
            let phases = phases
            let isMoving = hasBegan || distance != .zero
            let release = hasFinished && setPaused != nil ? drag : nil
            (hasBegan, directEnd, drag) = hasFinished ? (false, nil, nil) : (isMoving, directEnd, drag)
            try post(distance, phase: distance == .zero ? nil : phases.moved)
            try post(.zero, phase: hasFinished && isMoving ? phases.ended : nil)
            try release?.release(into: &synthesis, at: clock)
        }

        private func post(_ distance: SIMD3<Int64>, phase: CGEventSource.ScrollPhase?) throws(PointerError) { try phase?.post(distance, from: source, at: origin, deliveringTo: deliver) }

        mutating func cancel() throws(PointerError) {
            defer {
                synthesis.cancel()
                window.reset()
                WheelEvent.Axis.allCases.forEach { axis in tracks[axis]?.reset() }
                (clock, hasBegan, directEnd, drag, origin) = (.zero, false, nil, nil, Origin())
            }
            try post(.zero, phase: hasBegan ? phases.cancelled : nil)
        }
    }

    private let state: Mutex<State>

    public init(
        capacity: Int, taggedWith userData: Int64 = 0, pointsPerLine: Double? = nil, deliveringTo deliver: @escaping @Sendable (CGEvent) -> Void = { event in event.post(tap: .cgSessionEventTap) }
    ) throws(PointerError) {
        let source = try CGEventSource.synthetic(taggedWith: userData, pointsPerLine: pointsPerLine)
        state = try Mutex(State(source: source, deliver: deliver, synthesis: ScrollSynthesis(capacity: capacity), window: Window(capacity: capacity)))
    }

    // --- [CONFIGURATION]

    public func configure(_ channels: [WheelEvent.Axis: Channel]) throws(PointerError) {
        try state.withLock { state throws(PointerError) in
            let incoming = channels.mapValues(Track.init)
            switch state.tracks.first(where: { axis, track in channels[axis] != track.channel }) {
            case nil: state.tracks.merge(incoming) { held, _ in held }
            case .some:
                try state.cancel()
                state.tracks = incoming
            }
        }
    }

    public func attach(_ setPaused: (@Sendable (Bool) -> Void)?) throws(PointerError) {
        try state.withLock { state throws(PointerError) in
            state.setPaused = setPaused
            switch setPaused {
            case let resume?: resume(!state.isPending)
            case nil: try state.cancel()
            }
        }
    }

    // --- [INPUT]

    public func receive(_ count: Int64, along axis: WheelEvent.Axis, at timestamp: Duration, elapsed: Duration? = nil) throws(PointerError) -> (steps: Double, points: Double)? {
        try state.withLock { state throws(PointerError) in try state.tracks[axis]?.receive(count, at: timestamp, elapsed: elapsed) }
    }

    public func scroll(_ distance: SIMD3<Double>, using conversion: Conversion, at timestamp: Duration, from origin: Origin = Origin()) throws(PointerError) {
        try state.withLock { state throws(PointerError) in
            try Range.nonnegative.check(conversion.threshold, conversion.directionLock)
            let delay = try conversion.release.forward
            let momentum = try conversion.momentum.forward
            try PointerError.require(conversion.recent >= .zero, .reversedInterval(conversion.recent))
            let points = state.window.receive(distance, using: conversion, at: timestamp)
            let elapsed = state.drag.map { timestamp - $0.time } ?? .zero
            let velocity = elapsed > .zero && elapsed <= delay ? points / (elapsed / .seconds(1)) : .zero
            state.clock = max(state.clock, timestamp)
            state.drag = points == .zero ? state.drag : Drag(time: timestamp, velocity: velocity, momentum: momentum)
            state.directEnd = timestamp + delay
            state.origin = origin
            try state.synthesis.receive(points: points, at: state.clock)
            try state.emit(at: state.clock)
            state.setPaused?(!state.isPending)
        }
    }

    public func scroll(
        _ points: Double, along axis: WheelEvent.Axis, transformedBy transform: WheelEvent.Transform = .init(), at timestamp: Duration, from origin: Origin = Origin()
    ) throws(PointerError) {
        try state.withLock { state throws(PointerError) in
            state.drag = nil
            state.window.reset()
            let channel = state.tracks[axis]?.channel
            let distance = channel?.direction == .natural ? -points : points
            let motion = transform(axis.vector(distance))
            state.clock = max(state.clock, timestamp)
            (state.directEnd, state.origin) = (timestamp + (channel?.motion.gap ?? WheelTransfer.Timing().gap), origin)
            do throws(PointerError) { try state.synthesis.receive(points: motion, at: state.clock, smoothing: state.setPaused == nil ? nil : channel?.smoothing) } catch .capacity {
                try state.synthesis.receive(points: motion, at: state.clock)
            }
            try state.emit(at: state.clock)
            state.setPaused?(false)
        }
    }

    public func finish(along axis: WheelEvent.Axis, at timestamp: Duration) throws(PointerError) {
        try state.withLock { state throws(PointerError) in
            state.directEnd = state.tracks[axis] == nil ? state.directEnd : state.directEnd.map { _ in timestamp }
            try state.emit(at: timestamp)
        }
    }

    public func follow(_ sample: ScrollGesture.Sample?, timeConstant: Duration, at timestamp: Duration, from origin: Origin = Origin()) throws(PointerError) {
        try state.withLock { state throws(PointerError) in
            switch (sample?.phase, sample?.releaseVelocity) {
            case (.began, _), (.cancelled, _): try state.cancel()
            case (_, let velocity?):
                state.clock = max(state.clock, timestamp)
                try state.synthesis.beginMomentum(velocity: velocity, at: state.clock, timeConstant: state.setPaused == nil ? .zero : timeConstant)
                state.origin = origin
            case (.changed, nil), (.ended, nil), (nil, nil): return
            }
            state.setPaused?(!state.isPending)
        }
    }

    public func advance(to target: Duration) throws(PointerError) {
        _ = try state.withLockIfAvailable { state throws(PointerError) in
            try state.emit(at: target)
            state.setPaused?(!state.isPending)
        }
    }

    public func cancel() throws(PointerError) { try state.withLock { state throws(PointerError) in try state.cancel() } }
}

extension CGEventSource.ScrollPhase {
    fileprivate func post(_ distance: SIMD3<Int64>, from source: CGEventSource, at origin: ScrollSession.Origin, deliveringTo deliver: @Sendable (CGEvent) -> Void) throws(PointerError) {
        try source.postScroll(SIMD2(distance.x, distance.y), depth: distance.z, phase: self, at: origin.location, flags: origin.flags, deliveringTo: deliver)
    }
}
