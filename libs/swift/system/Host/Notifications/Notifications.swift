public import Foundation
internal import MemberwiseInit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class Registration: Sendable {
    private let end: @Sendable () -> Void

    init(end: @escaping @Sendable () -> Void) { self.end = end }

    deinit { end() }
}

@MemberwiseInit(.fileprivate) private final class Observer: NSObject, Sendable {
    private struct Filter: Hashable, Sendable {
        let name: Notification.Name
        let object: String?
        let suspension: DistributedNotificationCenter.SuspensionBehavior
    }

    private struct Group: Sendable {
        let observer: Observer
        var readers: [ObjectIdentifier: @Sendable (Notification) -> Void] = [:]

        mutating func add(_ reader: Observer, _ deliver: @escaping @Sendable (Notification) -> Void) -> Observer? {
            readers[ObjectIdentifier(reader)] = deliver
            return readers.count == 1 ? observer : nil
        }
    }

    private static let registration = Mutex(())
    private static let groups = Mutex<[Filter: Group]>([:])

    fileprivate let object: String?
    fileprivate let suspension: DistributedNotificationCenter.SuspensionBehavior

    private func filter(_ name: Notification.Name) -> Filter { Filter(name: name, object: object, suspension: suspension) }

    func subscribe(_ name: Notification.Name, _ deliver: @escaping @Sendable (Notification) -> Void) -> Registration {
        let key = filter(name)
        Self.registration.withLock { _ in Self.groups.withLock { $0[key, default: Group(observer: self)].add(self, deliver) }?.start(name) }
        return Registration { [self] in
            let removed = Self.registration.withLock { _ in
                let (reader, last) = Self.groups.withLock { groups in
                    let reader = groups[key]?.readers.removeValue(forKey: ObjectIdentifier(self))
                    let last = groups[key]?.readers.isEmpty == true ? groups.removeValue(forKey: key)?.observer : nil
                    return (reader, last)
                }
                last?.stop(name)
                return reader
            }
            extendLifetime(removed)
        }
    }

    private func start(_ name: Notification.Name) {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(receive), name: name, object: object, suspensionBehavior: suspension)
    }

    private func stop(_ name: Notification.Name) { DistributedNotificationCenter.default().removeObserver(self, name: name, object: object) }

    @objc private func receive(_ notification: Notification) {
        let key = filter(notification.name)
        let readers = Self.groups.withLock { groups in groups[key].flatMap { $0.observer === self ? $0.readers.values : nil } }
        readers?.forEach { deliver in deliver(notification) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream where Element: Sendable {
    init<Owners: Collection & Sendable, Failure: Error>(bufferingPolicy: Continuation.BufferingPolicy, observing register: (Continuation) throws(Failure) -> Owners) throws(Failure) {
        let (stream, continuation) = Self.makeStream(bufferingPolicy: bufferingPolicy)
        let owners = try register(continuation)
        switch owners.first {
        case nil: continuation.finish()
        case .some: continuation.onTermination = { _ in extendLifetime(owners) }
        }
        self = stream
    }

    public init<Message>(
        _ read: @escaping @MainActor (Message) -> Element, bufferingPolicy: Continuation.BufferingPolicy = .unbounded,
        observing observe: (_ observer: @escaping @MainActor (Message) -> Void) -> NotificationCenter.ObservationToken
    ) { self.init(bufferingPolicy: bufferingPolicy, observing: { continuation in CollectionOfOne(observe { message in continuation.yield(read(message)) }) }) }
}

extension NotificationCenter {
    private func signals(_ observe: (AsyncStream<Void>.Continuation) -> ObservationToken) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1), observing: { continuation in CollectionOfOne(observe(continuation)) })
    }

    public func signals<Identifier: MessageIdentifier, Message: MainActorMessage>(of subject: Message.Subject.Type, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message {
        AsyncStream({ (_: Message) in () }, bufferingPolicy: .bufferingNewest(1), observing: { observer in addObserver(of: subject, for: identifier, using: observer) })
    }

    public func signals<Identifier: MessageIdentifier, Message: MainActorMessage>(of subject: Message.Subject, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message, Message.Subject: AnyObject {
        AsyncStream({ (_: Message) in () }, bufferingPolicy: .bufferingNewest(1), observing: { observer in addObserver(of: subject, for: identifier, using: observer) })
    }

    public func signals<Identifier: MessageIdentifier, Message: AsyncMessage>(of subject: Message.Subject.Type, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message { signals { signal in addObserver(of: subject, for: identifier) { _ in signal.yield() } } }

    public func signals<Identifier: MessageIdentifier, Message: AsyncMessage>(of subject: Message.Subject, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message, Message.Subject: AnyObject { signals { signal in addObserver(of: subject, for: identifier) { _ in signal.yield() } } }
}

extension DistributedNotificationCenter {
    public static func notifications<Element: Sendable>(
        named names: Set<Notification.Name>, object: String? = nil, suspensionBehavior: SuspensionBehavior = .deliverImmediately,
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(1), _ decode: @escaping @Sendable (Notification) -> Element?
    ) -> AsyncStream<Element> {
        let observer = Observer(object: object, suspension: suspensionBehavior)
        return notifications(named: names, bufferingPolicy: bufferingPolicy, decode, observing: observer.subscribe)
    }

    static func notifications<Element: Sendable>(
        named names: Set<Notification.Name>, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy, _ decode: @escaping @Sendable (Notification) -> Element?,
        observing observe: (Notification.Name, @escaping @Sendable (Notification) -> Void) -> Registration
    ) -> AsyncStream<Element> {
        AsyncStream(
            bufferingPolicy: bufferingPolicy,
            observing: { continuation in
                let deliver: @Sendable (Notification) -> Void = { notification in
                    switch decode(notification) {
                    case let element?: continuation.yield(element)
                    case nil: return
                    }
                }
                return names.map { name in observe(name, deliver) }
            })
    }
}
