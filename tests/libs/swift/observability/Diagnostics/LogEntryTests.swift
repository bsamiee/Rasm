internal import CustomDump
internal import Encoding
internal import Errors
internal import Foundation
internal import OSLog
internal import Processes
internal import System
internal import Testing

@testable internal import Diagnostics

// --- [CONSTANTS] -----------------------------------------------------------------------

private let record = #"""
    {"timezoneName":"","messageType":"Default","eventType":"logEvent","subsystem":"com.apple.coreanimation","category":"Brightness","processImagePath":"\/System\/Library\/PrivateFrameworks\/SkyLight.framework\/Versions\/A\/Resources\/WindowServer","senderImagePath":"\/System\/Library\/Frameworks\/QuartzCore.framework\/Versions\/A\/QuartzCore","timestamp":"2026-11-26 04:14:55.319344-0600","eventMessage":"Display 1 commitBrightness","processID":640}
    """#
private let logger = Logger(subsystem: String(reflecting: LogEntryTests.self), category: "LogEntry")

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct LogEntryTests {
    @Test
    func decodesLogRecordIntoOSLogFields() throws {
        let entry = try JSONDecoder().decode(LogEntry.self, from: Data(record.utf8))
        let written = try #require(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(timeZone: TimeZone(secondsFromGMT: -6 * 3600), year: 2026, month: 11, day: 26, hour: 4, minute: 14, second: 55, nanosecond: 319_344_000)
            )
        )
        let drift: TimeInterval = abs(entry.date.timeIntervalSince(written))
        #expect(drift.isLess(than: 1e-6))
        expectNoDifference(entry.level, .notice)
        expectNoDifference(entry.processIdentifier, 640)
        expectNoDifference(entry.composedMessage, "Display 1 commitBrightness")
        let encoded = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(entry))
        expectNoDifference(encoded["level"], .string("notice"))
    }

    @Test
    func readsOwnErrorsAndFaultsNewestFirst() async throws {
        let token = UUID().uuidString
        logger.error("error \(token, privacy: .public)")
        logger.fault("fault \(token, privacy: .public)")
        let entries = try await LogEntry.history(of: .process(ProcessInstance.current()), since: .distantPast, limit: 10, containing: token)
        expectNoDifference(entries.map(\.level), [.fault, .error])
        expectNoDifference(entries.map(\.composedMessage), ["fault \(token)", "error \(token)"])
    }

    @Test
    func signatureLookupFailureIsPropagatedOnlyForDefaultScope() async throws {
        let own: LogEntry.Source = try .process(ProcessInstance.current())
        let since = Date(timeIntervalSinceReferenceDate: 0)
        let rejected = DomainError<DiagnosticReason>(subject: "signature-lookup", reason: .system(.permissionDenied))
        let lookup: @Sendable (FilePath) throws(DomainError<DiagnosticReason>) -> CodeSignatureInfo? = { _ throws(DomainError<DiagnosticReason>) in throw rejected }
        await #expect(throws: rejected) {
            try await LogEntry.history(of: own, since: since, limit: 1, codeSignature: lookup)
        }
        _ = try await LogEntry.history(of: own, since: since, limit: 1, levels: [.fault], codeSignature: lookup)
    }

    @Test
    func historyExcludesEntriesBeforeItsStart() async throws {
        let token = UUID().uuidString
        let own: LogEntry.Source = try .process(ProcessInstance.current())
        logger.error("before \(token, privacy: .public)")
        let read = try await LogEntry.history(of: own, since: .distantPast, limit: 1, containing: token)
        let before = try #require(read.first)
        logger.error("after \(token, privacy: .public)")
        let start = Date(timeIntervalSinceReferenceDate: before.date.timeIntervalSinceReferenceDate.nextUp)
        let entries = try await LogEntry.history(of: own, since: start, limit: 10, containing: token)
        expectNoDifference(entries.map(\.composedMessage), ["after \(token)"])
    }

    @Test
    func historyKeepsTheNewestEntriesUpToItsLimit() async throws {
        let token = UUID().uuidString
        for index in 1...3 { logger.error("\(index, privacy: .public) \(token, privacy: .public)") }
        let entries = try await LogEntry.history(of: .process(ProcessInstance.current()), since: .distantPast, limit: 2, containing: token)
        expectNoDifference(entries.map(\.composedMessage), ["3 \(token)", "2 \(token)"])
    }
}
