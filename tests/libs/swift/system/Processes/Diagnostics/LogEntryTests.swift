internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Testing

@testable internal import Processes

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

    @Test func followTellsAReaderThatMessagesWereDropped() throws {
        let streamed = ["Filtering the log data using \"process == 640\"", record, "=== Messages dropped during live streaming (use `log show` to see what they were)", ""]
        let updates = try streamed.compactMap { line in try LogEntry.Update(streamed: line) }.map { update -> pid_t in
            switch update {
            case .entry(let entry): entry.processIdentifier
            case .dropped: 0
            }
        }
        expectNoDifference(updates, [640, 0])
    }

    @Test(arguments: [([LogEntry.Level.debug, .info, .notice], "debug"), ([.notice, .info], "info"), ([.notice, .fault], "default")]) func streamsTheMostVerboseLevelRequested(
        levels: [LogEntry.Level], expected: String
    ) { expectNoDifference(LogEntry.Filter.matching(levels: Set(levels)).streamedLevel, expected) }

    @Test(arguments: [1, 3, 10]) func historyStopsAtItsLimitAcrossEmptyAndPartialPages(limit: Int) throws {
        let start = Date.testEpoch
        let rows = [-1, 0, 1, 6, 7].map { offset in
            LogEntry(date: start.addingTimeInterval(Double(offset)), level: .error, processIdentifier: 42, process: "Editor", sender: "Editor", subsystem: "", category: "", composedMessage: "")
        }
        var pages: [ClosedRange<Double>] = []
        let entries = try LogEntry.newest(limit, since: start, until: start.addingTimeInterval(8), over: .seconds(2)) { lower, upper in
            pages.append(lower.timeIntervalSince(start)...(upper?.timeIntervalSince(start) ?? 8))
            return rows.filter { row in row.date >= lower && row.date < (upper ?? .distantFuture) }
        }
        expectNoDifference(entries.map(\.date), [7, 6, 1, 0].prefix(limit).map { offset in start.addingTimeInterval(offset) })
        expectNoDifference(pages, limit == 1 ? [6...8] : [6...8, 2...6, 0...2])
    }
}
