internal import Concurrency
public import CoreGraphics
internal import Darwin
internal import MacOSSPI

// --- [VALUES] --------------------------------------------------------------------------

private let eventTimebase = mach_timebase_info_data_t.current

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerAxes: Codable, Hashable, Sendable {
    public var scale: SIMD2<Double> { didSet { scale = Self.usable(scale, over: oldValue) } }
    public var isSwapped: Bool
    public var discarded: WheelEvent.Axes
    public var rotation: Double { didSet { rotation = rotation.isFinite ? rotation : oldValue } }

    public init(scale: SIMD2<Double> = .one, isSwapped: Bool = false, rotation: Double = 0, discarded: WheelEvent.Axes = []) {
        self.discarded = discarded.intersection([.horizontal, .vertical])
        (self.scale, self.isSwapped, self.rotation) = (Self.usable(scale, over: .one), isSwapped, rotation.isFinite ? rotation : 0)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            scale: try fields.decode(SIMD2<Double>.self, forKey: .scale), isSwapped: try fields.decode(Bool.self, forKey: .isSwapped), rotation: try fields.decode(Double.self, forKey: .rotation),
            discarded: try fields.decode(WheelEvent.Axes.self, forKey: .discarded))
    }

    private static func usable(_ scale: SIMD2<Double>, over fallback: SIMD2<Double>) -> SIMD2<Double> { fallback.replacing(with: scale, where: (scale .!= 0) .& (scale - scale .== 0)) }

    public func callAsFunction(_ delta: SIMD2<Double>) -> SIMD2<Double> {
        let moved = (isSwapped ? SIMD2(delta.y, delta.x) : delta) * scale
        let rotated = rotation == 0 ? moved : moved * cos(rotation) + SIMD2(-moved.y, moved.x) * sin(rotation)
        return SIMD2(discarded.contains(.horizontal) ? 0 : rotated.x, discarded.contains(.vertical) ? 0 : rotated.y)
    }
}

public struct PointerTrack: Sendable {
    private var senderID: UInt64?
    private var position: CGPoint?

    public init() {}

    public mutating func move(_ event: CGEvent, from sender: UInt64?, by axes: PointerAxes? = nil, isDelivered: Bool = true) -> Bool {
        let (delta, location, changes) = (event.pointerDelta, event.location, sender != senderID)
        let start = (changes ? nil : position) ?? CGPoint(x: location.x - delta.x, y: location.y - delta.y)
        senderID = sender
        position = isDelivered ? axes.map { axes in event.rewritePointer(from: start, by: axes(delta), unaccelerated: axes(event.unacceleratedPointerDelta)) } ?? location : start
        return changes
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEvent {
    private static let movementTypes: Set<CGEventType> = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    public var senderID: UInt64? {
        let id = UInt64(bitPattern: getIntegerValueField(.eventSourceSenderID))
        return id == 0 ? nil : id
    }

    var isDirectionInvertedFromDevice: Bool {
        get { getIntegerValueField(.scrollWheelEventIsDirectionInvertedFromDevice) != 0 }
        set { setIntegerValueField(.scrollWheelEventIsDirectionInvertedFromDevice, value: newValue ? 1 : 0) }
    }

    public var pointerDelta: SIMD2<Double> { SIMD2(getDoubleValueField(.mouseEventDeltaX), getDoubleValueField(.mouseEventDeltaY)) }
    public var unacceleratedPointerDelta: SIMD2<Double> { SIMD2(getDoubleValueField(.eventUnacceleratedPointerMovementX), getDoubleValueField(.eventUnacceleratedPointerMovementY)) }

    public func uptime(readAt now: Duration = SuspendingClock().systemEpoch.duration(to: .now)) -> Duration { Duration(eventTime: timestamp, readAt: now) }

    public func rewritePointer(from location: CGPoint, by displacement: SIMD2<Double>, unaccelerated: SIMD2<Double>? = nil) -> CGPoint {
        let isMovement = Self.movementTypes.contains(type)
        let next = CGPoint(x: location.x + displacement.x, y: location.y + displacement.y)
        switch (isMovement, next.x.isFinite && next.y.isFinite) {
        case (true, true):
            writeMovement(displacement, raw: unaccelerated ?? displacement)
            self.location = next
            return next
        case (true, false): return self.location
        case (false, _): return location
        }
    }

    public func setPointerMovement(from origin: SIMD2<Double>, to destination: SIMD2<Double>) {
        let delta = destination.rounded(.toNearestOrAwayFromZero) - origin.rounded(.toNearestOrAwayFromZero)
        writeMovement(delta, raw: destination - origin)
    }

    private func writeMovement(_ delta: SIMD2<Double>, raw: SIMD2<Double>) {
        func word(_ amount: Double) -> Int64 { Int64(Int32(exactly: amount.rounded()) ?? (amount < 0 ? .min : .max)) }
        setIntegerValueField(.mouseEventDeltaX, value: word(delta.x))
        setIntegerValueField(.mouseEventDeltaY, value: word(delta.y))
        setDoubleValueField(.eventUnacceleratedPointerMovementX, value: raw.x)
        setDoubleValueField(.eventUnacceleratedPointerMovementY, value: raw.y)
    }

    public func rewriteScroll(
        horizontal: WheelEvent.Direction? = nil, vertical: WheelEvent.Direction? = nil, depth: WheelEvent.Direction? = nil, transform: WheelEvent.Transform = .init(),
        suppressing suppressed: WheelEvent.Axes = []
    ) {
        let current: WheelEvent.Direction = isDirectionInvertedFromDevice ? .natural : .reversed
        func factor(_ axis: WheelEvent.Axis, _ direction: WheelEvent.Direction?) -> Double {
            suppressed.contains(axis) ? 0 : transform.scale[axis.index] * (direction.map { $0 != current } == true ? -1 : 1)
        }
        let factors = SIMD3(factor(.horizontal, horizontal), factor(.vertical, vertical), factor(.depth, depth))
        let indices = transform.permutation.indices
        switch type {
        case .scrollWheel where factors != .one || transform.permutation != .xyz:
            let hid = copyHIDEvent()
            let axes: [3 of HIDScrollAxis] = [.horizontal, .vertical, .depth]
            let data: [3 of (line: Int64, fixed: Int64, point: Int64, raw: Double, accelerated: Double)] = [axes[0].read(self), axes[1].read(self), axes[2].read(self)]
            let device = SIMD3<Double>(hid?.scrollDelta(on: .horizontal) ?? 0, hid?.scrollDelta(on: .vertical) ?? 0, hid?.scrollDelta(on: .depth) ?? 0)
            axes.indices.forEach { index in
                let (source, factor) = (indices[index], factors[index])
                let delta = data[source]
                func scaled<Word: FixedWidthInteger>(_ value: Int64) -> Word {
                    let product = (Double(value) * factor).rounded()
                    return Word(clamping: Int64(exactly: product) ?? (product < 0 ? .min : .max))
                }
                axes[index].write(to: self, line: scaled(delta.line), fixed: scaled(delta.fixed), point: scaled(delta.point), raw: delta.raw * factor, accelerated: delta.accelerated * factor)
                hid?.setScrollDelta(on: axes[index], to: device[source] * factor)
            }
        default: return
        }
    }
}

extension Duration {
    init(eventTime: CGEventTimestamp, readAt now: Self, timebase: mach_timebase_info_data_t? = eventTimebase) {
        let nanoseconds = Self.nanoseconds(eventTime)
        switch timebase {
        case let base? where (base.numer > base.denom && now > nanoseconds) || (base.numer < base.denom && now < nanoseconds):
            let ticks = base.duration(to: eventTime) ?? nanoseconds
            let reference = max(.zero, now)
            self = (ticks - reference).attoseconds.magnitude < (nanoseconds - reference).attoseconds.magnitude ? ticks : nanoseconds
        default: self = nanoseconds
        }
    }
}
