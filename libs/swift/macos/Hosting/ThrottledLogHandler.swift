internal import Containers
internal import Encoding
internal import Foundation
public import Logging
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private enum Diagnostic: Hashable, Sendable {
    struct Cause: Hashable, Sendable {
        let parent: Int?
        let domain: String
        let name: String
    }

    case error(Logger.Level, [Cause])
    case message(Logger.Level, String, metadata: [String: String])
}

private final class Occurrences: Sendable {
    private let counts: Mutex<BoundedCache<Diagnostic, Int>>

    init(capacity: Int) { counts = Mutex(BoundedCache(capacity: capacity)) }

    func record(_ diagnostic: Diagnostic) -> Int {
        counts.withLock { held in
            let next = held[diagnostic].map { count in count == .max ? count : count + 1 } ?? 1
            held[diagnostic] = next
            return next
        }
    }
}

public struct ThrottledLogHandler: LogHandler {
    private var handler: any LogHandler
    private let occurrences: Occurrences

    public init(_ handler: any LogHandler, capacity: Int = 1024) {
        self.handler = handler
        occurrences = Occurrences(capacity: capacity)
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
        let outgoing: LogEvent? = (handler.logLevel <= event.level ? event : nil).flatMap { event in
            let diagnostic: Diagnostic =
                event.error.map { error in .error(event.level, error.loggedCauses().map { cause in .init(parent: cause.parent, domain: cause.identity.domain, name: cause.identity.name) }) }
                ?? .message(event.level, event.message.description, metadata: metadata.mapValues(\.description))
            let count = occurrences.record(diagnostic)
            return switch count {
            case 1: event
            case let repeated where repeated.nonzeroBitCount == 1:
                {
                    var passed = event
                    passed.metadata = (event.metadata ?? [:]).merging(["occurrences": .stringConvertible(count)]) { _, counted in counted }
                    return passed
                }()
            default: nil
            }
        }
        let emit: (() -> Void)? = outgoing.map { passed in { handler.log(event: passed) } }
        emit?()
    }
}
