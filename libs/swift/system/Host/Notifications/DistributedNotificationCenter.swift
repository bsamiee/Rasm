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
        notifications(named: names, bufferingPolicy: bufferingPolicy, decode) { name, deliver in
            let observer = Observer(deliver: deliver)
            Self.default().addObserver(observer, selector: #selector(Observer.receive), name: name, object: object, suspensionBehavior: suspensionBehavior)
            return Registration { DistributedNotificationCenter.default().removeObserver(observer) }
        }
    }

    static func notifications<Element: Sendable>(
        named names: Set<Notification.Name>, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy, _ decode: @escaping @Sendable (Notification) -> Element?,
        observing observe: (Notification.Name, @escaping @Sendable (Notification) -> Void) -> Registration
    ) -> AsyncStream<Element> {
        AsyncStream(
            bufferingPolicy: bufferingPolicy,
            observing: { continuation in
                names.map { name in observe(name) { notification in [decode(notification)].compactMap(\.self).forEach { element in continuation.yield(element) } } }
            })
    }
}
