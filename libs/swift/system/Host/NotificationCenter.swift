public import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NotificationCenter {
    public func stream<Element: Sendable>(
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(1), _ observe: (NotificationCenter, AsyncStream<Element>.Continuation) -> [ObservationToken]
    ) -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream(bufferingPolicy: bufferingPolicy)
        let tokens = observe(self, continuation)
        continuation.onTermination = { _ in tokens.forEach(self.removeObserver) }
        return stream
    }
}
