@unsafe @preconcurrency internal import CoreFoundation
internal import Foundation
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package enum DistributedNotification: Sendable {
    // --- [STATE]

    private struct Registry: ~Copyable {
        var nextToken: UInt = 0
        var observers: [UInt: @Sendable (String) -> Void] = [:]

        mutating func insert(_ deliver: @escaping @Sendable (String) -> Void) -> UInt {
            repeat {
                nextToken &+= 1
            } while nextToken == 0 || observers[nextToken] != nil
            observers[nextToken] = deliver
            return nextToken
        }
    }

    private static let registry = Mutex(Registry())

    private static let callback: CFNotificationCallback = { _, observer, name, _, _ in
        guard let observer = unsafe observer else { return }
        let token = UInt(bitPattern: observer)
        guard let deliver = registry.withLock({ state in state.observers[token] }) else { return }
        deliver(name.map { cfName in cfName.rawValue as String } ?? "")
    }

    // --- [STREAMS]

    package static func stream(
        names: some Sequence<String>,
        object: String? = nil,
        bufferingPolicy: AsyncStream<Void>.Continuation.BufferingPolicy = .bufferingNewest(1),
    ) -> AsyncStream<Void> {
        makeStream(names: names, object: object, bufferingPolicy: bufferingPolicy) { _ in () }
    }

    package static func notifications(
        names: some Sequence<String>,
        object: String? = nil,
        bufferingPolicy: AsyncStream<String>.Continuation.BufferingPolicy = .bufferingNewest(1),
    ) -> AsyncStream<String> {
        makeStream(names: names, object: object, bufferingPolicy: bufferingPolicy) { name in name }
    }

    private static func makeStream<Element: Sendable>(
        names: some Sequence<String>,
        object: String?,
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy,
        transform: @escaping @Sendable (String) -> Element,
    ) -> AsyncStream<Element> {
        let (events, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        var seen: Set<String> = []
        let uniqueNames = names.filter { name in seen.insert(name).inserted }
        guard !uniqueNames.isEmpty else {
            continuation.finish()
            return events
        }
        let token = registry.withLock { state in
            state.insert { name in continuation.yield(transform(name)) }
        }
        let center = CFNotificationCenterGetDistributedCenter()
        let observer = unsafe UnsafeRawPointer(bitPattern: token)
        let cfObject = object.map { value in value as CFString }
        withExtendedLifetime(cfObject) {
            let objectPointer = unsafe cfObject.map { value in unsafe Unmanaged.passUnretained(value).toOpaque() }
            for name in uniqueNames {
                unsafe CFNotificationCenterAddObserver(center, observer, callback, name as CFString, objectPointer, .deliverImmediately)
            }
        }
        continuation.onTermination = { _ in
            let removed = registry.withLock { state in state.observers.removeValue(forKey: token) != nil }
            guard removed else { return }
            unsafe CFNotificationCenterRemoveEveryObserver(
                CFNotificationCenterGetDistributedCenter(),
                UnsafeRawPointer(bitPattern: token),
            )
        }
        return events
    }
}
