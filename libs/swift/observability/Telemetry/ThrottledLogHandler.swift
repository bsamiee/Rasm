import Encoding
import Foundation
package import Logging

import struct os.OSAllocatedUnfairLock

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

private struct Occurrences: Sendable {
    private static let capacity = 1024
    private var counts: [Diagnostic: Int] = [:]
    private var insertionOrder: [Diagnostic] = []
    private var oldest = 0

    mutating func record(_ diagnostic: Diagnostic) -> Int {
        if let count = counts[diagnostic] {
            let next = count == .max ? count : count + 1
            counts[diagnostic] = next
            return next
        }
        if insertionOrder.count < Self.capacity {
            insertionOrder.append(diagnostic)
        } else {
            counts.removeValue(forKey: insertionOrder[oldest])
            insertionOrder[oldest] = diagnostic
            oldest = (oldest + 1) % Self.capacity
        }
        counts[diagnostic] = 1
        return 1
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

package struct ThrottledLogHandler: LogHandler {
    // --- [STATE]

    private var handler: any LogHandler
    private let occurrences = OSAllocatedUnfairLock(initialState: Occurrences())

    package init(_ handler: any LogHandler) { self.handler = handler }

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
        let diagnostic: Diagnostic
        if let error = event.error {
            let causes = ErrorCauses(error)
            guard causes.isComplete else {
                handler.log(event: event)
                return
            }
            diagnostic = .error(causes.nodes.map { node in Diagnostic.Cause(parent: node.parent, domain: node.bridged.domain, code: node.bridged.code) })
        } else {
            diagnostic = .message(event.message.description, metadata: metadata.mapValues(\.description))
        }
        let count = occurrences.withLock { occurrences in occurrences.record(diagnostic) }
        guard count.nonzeroBitCount == 1 else { return }
        var passed = event
        if count > 1 { passed.metadata = (event.metadata ?? [:]).merging(["occurrences": .stringConvertible(count)]) { _, counted in counted } }
        handler.log(event: passed)
    }
}
