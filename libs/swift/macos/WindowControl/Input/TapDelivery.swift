internal import Concurrency
internal import CoreGraphics
internal import DequeModule
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct TapDelivery: Sendable {
    struct Queue: Sendable {
        private var controls = Deque<(after: UInt64, delivery: TapDelivery)>()
        private var published: UInt64 = 0
        private var delivered: UInt64 = 0
        private var draining = false
        var routing = false
        var missed: Duration?

        mutating func append(_ delivery: TapDelivery?) {
            switch delivery {
            case let delivery?: controls.append((published, delivery))
            case nil: ()
            }
        }

        mutating func publish(_ delivery: TapDelivery?, to slot: inout TapDelivery?) -> Bool {
            routing = false
            slot = delivery
            published &+= delivery == nil ? 0 : 1
            return missed != nil || delivered != published || !controls.isEmpty
        }

        mutating func next(_ owns: inout Bool, from ring: RingBuffer<TapDelivery>) -> TapDelivery? {
            let occupied = draining && !owns
            let next = occupied || routing ? nil : pop(from: ring)
            (owns, draining) = (next != nil, occupied || next != nil)
            return next
        }

        private mutating func pop(from ring: RingBuffer<TapDelivery>) -> TapDelivery? {
            switch controls.first {
            case let control? where control.after == delivered: return controls.removeFirst().delivery
            case _ where delivered != published:
                let delivery = ring.popFirst()
                delivered &+= delivery == nil ? 0 : 1
                return delivery
            default: return nil
            }
        }
    }

    struct Alarm: Equatable, Sendable {
        let source: UUID
        let deadline: Duration
        let readsFlags: Bool
    }

    var events: [InputEvent] = []
    var move: (location: CGPoint, timestamp: Duration)?
    var retired: (active: InstalledTap, pointer: InstalledTap?)?
    var activation: (@Sendable () -> Void)?
    var cancellation: (@Sendable () -> Void)?
    var gestures: (@Sendable (Duration) -> Void)?
    var withdrawn: Task<Void, Never>?
    var alarm: Alarm?
    var replay: TapReplay.Batch?
    var finished: Deferred<Void, Never>?

    var isEmpty: Bool {
        events.isEmpty && move == nil && retired == nil && activation == nil && cancellation == nil && gestures == nil && withdrawn == nil && alarm == nil && replay == nil && finished == nil
    }
}
