public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream where Element: Sendable {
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
    where Identifier.MessageType == Message { AsyncStream({ _ in }, bufferingPolicy: .bufferingNewest(1), observing: { observer in addObserver(of: subject, for: identifier, using: observer) }) }

    public func signals<Identifier: MessageIdentifier, Message: MainActorMessage>(of subject: Message.Subject, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message, Message.Subject: AnyObject {
        AsyncStream({ _ in }, bufferingPolicy: .bufferingNewest(1), observing: { observer in addObserver(of: subject, for: identifier, using: observer) })
    }

    public func signals<Identifier: MessageIdentifier, Message: AsyncMessage>(of subject: Message.Subject.Type, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message { signals { signal in addObserver(of: subject, for: identifier) { _ in signal.yield() } } }

    public func signals<Identifier: MessageIdentifier, Message: AsyncMessage>(of subject: Message.Subject, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message, Message.Subject: AnyObject { signals { signal in addObserver(of: subject, for: identifier) { _ in signal.yield() } } }
}
