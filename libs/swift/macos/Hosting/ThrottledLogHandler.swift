internal import Containers
internal import Encoding
internal import Foundation
package import Logging
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

private enum Diagnostic: Hashable, Sendable {
    struct Cause: Hashable, Sendable {
        let parent: Int?
        let domain: String
        let code: Int
        let reason: String?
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

// --- [SERVICES] ------------------------------------------------------------------------

package struct ThrottledLogHandler: LogHandler {
    // --- [CONFIGURATION]

    package struct Configuration: Equatable, Sendable {
        package static let defaultCapacity = 1024

        package var capacity: Int

        package init(capacity: Int = Self.defaultCapacity) { self.capacity = max(1, capacity) }
    }

    // --- [STATE]

    private var handler: any LogHandler
    private let occurrences: Occurrences

    package init(_ handler: any LogHandler, configuration: Configuration = .init()) {
        self.handler = handler
        occurrences = Occurrences(capacity: configuration.capacity)
    }

    package init(_ handler: any LogHandler, capacity: Int) { self.init(handler, configuration: Configuration(capacity: capacity)) }

    package var logLevel: Logger.Level {
        get { handler.logLevel }
        set { handler.logLevel = newValue }
    }

    package var metadata: Logger.Metadata {
        get { handler.metadata }
        set { handler.metadata = newValue }
    }

    package var metadataProvider: Logger.MetadataProvider? {
        get { handler.metadataProvider }
        set { handler.metadataProvider = newValue }
    }

    package subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { handler[metadataKey: key] }
        set { handler[metadataKey: key] = newValue }
    }

    // --- [RECORDS]

    package func log(event: LogEvent) {
        let outgoing: LogEvent? = (handler.logLevel <= event.level ? event : nil).flatMap { event in
            let diagnostic: Diagnostic =
                event.error.map { error in
                    .error(
                        event.level,
                        EncodedError(error: error).diagnosticCauses.map { node in
                            .init(parent: node.parent, domain: node.bridged.domain, code: node.bridged.code, reason: (node.original as? any ModuleError)?.reason.caseName)
                        })
                } ?? .message(event.level, event.message.description, metadata: metadata.mapValues(\.description))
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
