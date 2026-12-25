internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [FIXTURES] ------------------------------------------------------------------------

private let record = #"""
    {"timezoneName":"","messageType":"Default","eventType":"logEvent","subsystem":"com.apple.coreanimation","category":"Brightness","processImagePath":"\/System\/Library\/PrivateFrameworks\/SkyLight.framework\/Versions\/A\/Resources\/WindowServer","senderImagePath":"\/System\/Library\/Frameworks\/QuartzCore.framework\/Versions\/A\/QuartzCore","timestamp":"2026-11-26 04:14:55.319344-0600","eventMessage":"Display 1 commitBrightness","processID":640}
    """#

// --- [TESTS] ---------------------------------------------------------------------------

struct LogEntryTests {
    @Test func decodesLogRecordIntoOSLogFields() throws {
        let entry = try JSONDecoder().decode(LogEntry.self, from: Data(record.utf8))
        let written = try #require(
            Calendar(identifier: .gregorian).date(
                from: DateComponents(timeZone: TimeZone(secondsFromGMT: -6 * 3600), year: 2026, month: 11, day: 26, hour: 4, minute: 14, second: 55, nanosecond: 319_344_000)))
        let drift: TimeInterval = abs(entry.date.timeIntervalSince(written))
        #expect(drift.isLess(than: 1e-6))
        expectNoDifference(entry.level, .notice)
        expectNoDifference(entry.processIdentifier, 640)
        expectNoDifference(entry.composedMessage, "Display 1 commitBrightness")
        let encoded = try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(entry))
        expectNoDifference(encoded["level"], .string("notice"))
    }

    @Test(.temporaryDirectory) func signatureLookupFailureIsPropagatedOnlyForDefaultScope() throws {
        let source = LogEntry.Source.executable(try #require(TemporaryDirectory.current))
        let rejected = HostingError(.system(.permissionDenied))
        let defaults = LogEntry.QueryConfiguration.defaultLevels
        let error = #expect(throws: HostingError.self) { try source.predicate(levels: nil, containing: nil, defaultLevels: defaults) { _ throws(HostingError) in throw rejected } }
        expectNoDifference(error?.reason[case: \.system], .permissionDenied)
        _ = try source.predicate(levels: [.fault], containing: nil, defaultLevels: defaults) { _ throws(HostingError) in throw rejected }
    }

    @Test(arguments: [0, 1, 3, 10]) func historyStopsAtItsLimitAcrossEmptyAndPartialWindows(limit: Int) throws {
        let start = Date.testEpoch
        let rows = [-1, 0, 1, 6, 7].map { offset in
            LogEntry(date: start.addingTimeInterval(Double(offset)), level: .error, processIdentifier: 42, process: "Editor", sender: "Editor", subsystem: "", category: "", composedMessage: "")
        }
        let entries = try LogEntry.history(earliest: start, limit: limit, endingAt: start.addingTimeInterval(8), windowSpan: .seconds(2)) { lower, upper in
            #expect(limit > 0)
            #expect(limit > 2 || upper == nil)
            return rows.filter { row in row.date >= lower && row.date < (upper ?? .distantFuture) }
        }
        let expected = [7, 6, 1, 0].prefix(limit).map { start.addingTimeInterval(Double($0)) }
        expectNoDifference(entries.map(\.date), expected)
    }
}
