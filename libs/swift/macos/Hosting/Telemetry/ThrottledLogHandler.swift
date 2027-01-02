internal import Containers
internal import Encoding
public import Logging

internal import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

public struct ThrottledLogHandler: LogHandler {
    private var handler: any LogHandler
    private let counts: OSAllocatedUnfairLock<BoundedCache<Diagnostic, Int>>
    private let maximumCauseDepth: Int

    public init(
        _ handler: any LogHandler, capacity: Int = AppLifecycle.LoggingConfiguration().diagnosticThrottleCapacity, maximumCauseDepth: Int = JSONLogHandler.Configuration().errorMaximumCauseDepth
    ) {
        self.handler = handler
        counts = OSAllocatedUnfairLock(initialState: BoundedCache(capacity: capacity))
        self.maximumCauseDepth = maximumCauseDepth
    }

    public var logLevel: Logger.Level {
        get { handler.logLevel }
        set { handler.logLevel = newValue }
    }

    public var metadata: Logger.Metadata {
        get { handler.metadata }
        set { handler.metadata = newValue }
    }

    public var metadataProvider: Logger.MetadataProvider? {
        get { handler.metadataProvider }
        set { handler.metadataProvider = newValue }
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { handler[metadataKey: key] }
        set { handler[metadataKey: key] = newValue }
    }

    public func log(event: LogEvent) {
        let count = event.level >= handler.logLevel ? occurrences(of: event) : 0
        let emit: (() -> Void)? =
            switch count {
            case 1: { handler.log(event: event) }
            case let repeated where repeated.nonzeroBitCount == 1:
                {
                    var passed = event
                    passed.metadata = (event.metadata ?? [:]).merging(["occurrences": .stringConvertible(count)]) { _, counted in counted }
                    handler.log(event: passed)
                }
            case _: nil
            }
        emit?()
    }

    private func occurrences(of event: LogEvent) -> Int {
        let diagnostic: Diagnostic =
            event.error.map { error in .error(event.level, error.loggedCauses(maximumDepth: maximumCauseDepth).map(\.identity)) }
            ?? .message(event.level, event.message.description, metadata: metadata.mapValues(\.description))
        return counts.withLock { held in
            let next = held.peek(diagnostic).map { count in count == .max ? count : count + 1 } ?? 1
            held[diagnostic] = next
            return next
        }
    }
}

private enum Diagnostic: Hashable, Sendable {
    case error(Logger.Level, [ErrorCause.Identity])
    case message(Logger.Level, String, metadata: [String: String])
}
