internal import Errors
internal import Foundation
package import Logging
internal import OrderedCollections
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

private enum Diagnostic: Hashable, Sendable {
    struct Cause: Hashable, Sendable {
        let parent: Int?
        let domain: String
        let code: Int
    }

    case error([Cause])
    case message(String, metadata: [String: String])
}

private final class Occurrences: Sendable {
    private let capacity: Int
    private let counts: Mutex<OrderedDictionary<Diagnostic, Int>> = Mutex([:])

    init(capacity: Int) { self.capacity = max(1, capacity) }

    func record(_ diagnostic: Diagnostic) -> Int {
        counts.withLock { held in
            let next = held.removeValue(forKey: diagnostic).map { count in count == .max ? count : count + 1 } ?? 1
            if held.count >= capacity { held.removeFirst() }
            held[diagnostic] = next
            return next
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct ThrottledLogHandler: LogHandler {
    // --- [STATE]

    private var handler: any LogHandler
    private let occurrences: Occurrences

    package init(_ handler: any LogHandler, capacity: Int = 1024) {
        self.handler = handler
        occurrences = Occurrences(capacity: capacity)
    }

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
        guard handler.logLevel <= event.level else { return }
        let diagnostic: Diagnostic =
            event.error.map { error in
                .error(ErrorCauseWalker(error).nodes.map { node in Diagnostic.Cause(parent: node.parent, domain: node.bridged.domain, code: node.bridged.code) })
            } ?? .message(event.message.description, metadata: metadata.mapValues(\.description))
        let count = occurrences.record(diagnostic)
        guard count.nonzeroBitCount == 1 else { return }
        var passed = event
        if count > 1 { passed.metadata = (event.metadata ?? [:]).merging(["occurrences": .stringConvertible(count)]) { _, counted in counted } }
        handler.log(event: passed)
    }
}
