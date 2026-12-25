public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.fileprivate) private final class Observer: NSObject, Sendable {
    fileprivate let deliver: @Sendable (Notification) -> Void

    @objc func receive(_ notification: Notification) { deliver(notification) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DistributedNotificationCenter {
    public static func notifications<Element: Sendable>(
        named names: Set<Notification.Name>, object: String? = nil, suspensionBehavior: SuspensionBehavior = .deliverImmediately,
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(1), _ decode: @escaping @Sendable (Notification) -> Element?
    ) -> AsyncStream<Element> {
        let (elements, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        switch names.first {
        case nil: continuation.finish()
        case .some:
            let observer = Observer { notification in
                switch decode(notification) {
                case let element?: continuation.yield(element)
                case nil: ()
                }
            }
            names.forEach { name in Self.default().addObserver(observer, selector: #selector(Observer.receive), name: name, object: object, suspensionBehavior: suspensionBehavior) }
            continuation.onTermination = { _ in DistributedNotificationCenter.default().removeObserver(observer) }
        }
        return elements
    }
}
