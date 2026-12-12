private import Foundation
private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class BlockingSlot<Value: Sendable>: Sendable {
    private let condition = NSCondition()
    private let value = Mutex<Value?>(nil)

    package init() {}

    package static func wait(_ start: (_ deliver: @escaping @Sendable (Value) -> Void) -> Void) -> Value {
        let slot = BlockingSlot<Value>()
        start(slot.deliver)
        return slot.wait()
    }

    package func deliver(_ delivered: Value) {
        condition.withLock {
            value.withLock { held in held = delivered }
            condition.broadcast()
        }
    }

    package func wait() -> Value {
        condition.withLock {
            while true {
                if let delivered = value.withLock({ held in held }) { return delivered }
                condition.wait()
            }
        }
    }
}
