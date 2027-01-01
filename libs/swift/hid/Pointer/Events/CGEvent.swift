internal import Concurrency
public import CoreGraphics
internal import Darwin
internal import MacOSSPI

// --- [VALUES] --------------------------------------------------------------------------

private let eventTimebase = mach_timebase_info_data_t.current

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGEvent {
    public var senderID: UInt64? {
        let id = UInt64(bitPattern: getIntegerValueField(.eventSourceSenderID))
        return id == 0 ? nil : id
    }

    var isDirectionInvertedFromDevice: Bool {
        get { getIntegerValueField(.scrollWheelEventIsDirectionInvertedFromDevice) != 0 }
        set { setIntegerValueField(.scrollWheelEventIsDirectionInvertedFromDevice, value: newValue ? 1 : 0) }
    }

    public func uptime(readAt now: Duration = SuspendingClock().systemEpoch.duration(to: .now)) -> Duration { Duration(eventTime: timestamp, readAt: now) }

    public func rewritePointer(from location: CGPoint, by displacement: CGVector) -> CGPoint {
        let destination: CGPoint? =
            switch type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: CGPoint(x: location.x + displacement.dx, y: location.y + displacement.dy)
            default: nil
            }
        switch destination {
        case let next? where next.x.isFinite && next.y.isFinite:
            let range = Double(Int16.min)...Double(Int16.max)
            setDoubleValueField(.mouseEventDeltaX, value: range.clamping(Double(displacement.dx)))
            setDoubleValueField(.mouseEventDeltaY, value: range.clamping(Double(displacement.dy)))
            self.location = next
            return next
        case .some: return self.location
        case nil: return location
        }
    }

    public func rewriteScroll(horizontal: WheelEvent.Direction = .unchanged, vertical: WheelEvent.Direction = .unchanged) {
        switch type {
        case .scrollWheel:
            lazy var current: WheelEvent.Direction = isDirectionInvertedFromDevice ? .natural : .reversed
            lazy var hid = HIDEventReference.canRewriteScroll() ? copyHIDEvent(of: self) : nil
            func rewrite(_ axis: HIDScrollAxis, _ direction: WheelEvent.Direction) {
                switch direction {
                case .suppress:
                    axis.write(to: self, line: 0, fixed: 0, point: 0)
                    hid?[axis] = 0
                case .unchanged, current: break
                case .natural, .reversed:
                    let delta = axis.read(self)
                    axis.write(
                        to: self, line: .init(clamping: -delta.line), fixed: .init(clamping: -delta.fixed), point: .init(clamping: -delta.point), raw: -delta.raw, accelerated: -delta.accelerated)
                    hid?[axis].negate()
                }
            }
            rewrite(.horizontal, horizontal)
            rewrite(.vertical, vertical)
        default: break
        }
    }
}

extension HIDEventReference {
    fileprivate subscript(axis: HIDScrollAxis) -> Double {
        get { scrollDelta(on: axis) }
        set { setScrollDelta(on: axis, to: newValue) }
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
