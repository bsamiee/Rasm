public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NotificationCenter {
    public func messages<Identifier: MessageIdentifier, Message: MainActorMessage, Element: Sendable>(
        of subject: Message.Subject.Type, for identifier: sending Identifier, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
        _ read: @escaping @MainActor (Message) -> Element
    ) -> AsyncStream<Element> where Identifier.MessageType == Message {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        continuation.hold(addObserver(of: subject, for: identifier) { message in continuation.yield(read(message)) })
        return stream
    }

    public func messages<Identifier: MessageIdentifier, Message: MainActorMessage, Element: Sendable>(
        of subject: sending Message.Subject, for identifier: sending Identifier, bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .unbounded,
        _ read: @escaping @MainActor (Message) -> Element
    ) -> AsyncStream<Element> where Identifier.MessageType == Message, Message.Subject: AnyObject {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        continuation.hold(addObserver(of: subject, for: identifier) { message in continuation.yield(read(message)) })
        return stream
    }

    public func signals<Identifier: MessageIdentifier, Message: MainActorMessage>(of subject: Message.Subject.Type, for identifier: sending Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message { messages(of: subject, for: identifier, bufferingPolicy: .bufferingNewest(1)) { _ in } }

    public func signals<Identifier: MessageIdentifier, Message: AsyncMessage>(of subject: Message.Subject.Type, for identifier: sending Identifier) -> AsyncStream<Void>
    where Identifier.MessageType == Message {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.hold(addObserver(of: subject, for: identifier) { _ in continuation.yield() })
        return stream
    }
}

extension AsyncStream.Continuation { fileprivate func hold(_ token: NotificationCenter.ObservationToken) { onTermination = { _ in withExtendedLifetime(token) {} } } }
