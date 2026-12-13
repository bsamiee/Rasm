internal import Concurrency
@unsafe @preconcurrency public import CoreFoundation
public import Foundation
internal import OrderedCollections

// --- [SERVICES] ------------------------------------------------------------------------

public enum DistributedNotification: Sendable {
    // --- [STATE]

    private static let registry = CallbackRegistry<@Sendable (Notification) -> Void>()

    private static let callback: CFNotificationCallback = { _, observer, name, object, userInfo in
        switch name {
        case let cfName?:
            let sender = unsafe object.map { object in unsafe Unmanaged<CFString>.fromOpaque(object).takeUnretainedValue() as String }
            let notification = Notification(name: .init(cfName.rawValue as String), object: sender, userInfo: userInfo as? [AnyHashable: Any])
            unsafe registry[observer]?(notification)
        case nil: ()
        }
    }

    // --- [STREAMS]

    package static func stream(names: some Sequence<String>, object: String? = nil, bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1)) -> AsyncStream<Void> {
        notifications(names: names, object: object, bufferingPolicy: bufferingPolicy) { _ in () }
    }

    public static func notifications<Element: Sendable>(
        names: some Sequence<String>, object: String? = nil, suspension: CFNotificationSuspensionBehavior = .deliverImmediately,
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(1), decoding: @escaping @Sendable (Notification) -> Element?
    ) -> AsyncStream<Element> {
        let (events, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let uniqueNames = OrderedSet(names)
        switch uniqueNames.first {
        case nil: continuation.finish()
        case .some:
            let registration = registry.register { notification in
                switch decoding(notification) {
                case let element?: continuation.yield(element)
                case nil: ()
                }
            }
            let center = CFNotificationCenterGetDistributedCenter()
            let cfObject = object.map { value in value as CFString }
            withExtendedLifetime(cfObject) {
                let objectPointer = unsafe cfObject.map { value in unsafe Unmanaged.passUnretained(value).toOpaque() }
                uniqueNames.forEach { name in unsafe CFNotificationCenterAddObserver(center, registration.context, callback, name as CFString, objectPointer, suspension) }
            }
            continuation.onTermination = { _ in
                registration.cancel()
                unsafe CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDistributedCenter(), registration.context)
            }
        }
        return events
    }
}
