public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncStream where Element: Sendable {
    public init<Message>(
        _ read: @escaping @MainActor (Message) -> Element, bufferingPolicy: Continuation.BufferingPolicy = .unbounded,
        observing observe: (_ observer: @escaping @MainActor (Message) -> Void) -> NotificationCenter.ObservationToken
    ) {
        self.init(bufferingPolicy: bufferingPolicy) { continuation in continuation.hold(observe { message in continuation.yield(read(message)) }) }
    }
}

extension AsyncStream.Continuation { fileprivate func hold(_ token: NotificationCenter.ObservationToken) { onTermination = { _ in withExtendedLifetime(token) {} } } }

extension NotificationCenter {
    public func signals<Identifier: MessageIdentifier, Message: MainActorMessage>(of subject: Message.Subject.Type, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message { AsyncStream({ _ in }, bufferingPolicy: .bufferingNewest(1)) { observer in addObserver(of: subject, for: identifier, using: observer) } }

    public func signals<Identifier: MessageIdentifier, Message: AsyncMessage>(of subject: Message.Subject.Type, for identifier: Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in continuation.hold(addObserver(of: subject, for: identifier) { _ in continuation.yield() }) }
    }
}
