public import Foundation

// --- [CONSTANTS] -----------------------------------------------------------------------

extension Date { public static let testEpoch = Date(timeIntervalSince1970: 1_735_689_600) }

extension Locale { public static let testPOSIX = Locale(identifier: "en_US_POSIX") }

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum NeverCompleting: Sendable {
    public static func wait() async throws(CancellationError) {
        let (stream, continuation) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next(isolation: nil)
        } onCancel: {
            continuation.finish()
        }
        throw CancellationError()
    }
}
