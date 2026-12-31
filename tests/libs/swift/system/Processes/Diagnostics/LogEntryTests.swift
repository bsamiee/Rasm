internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LogEntry.Update {
    fileprivate var message: String? {
        switch self {
        case .entry(let entry): entry.composedMessage
        case .dropped: nil
        }
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private let record = #"""
    {"timezoneName":"","messageType":"Default","eventType":"logEvent","subsystem":"com.apple.coreanimation","category":"Brightness","processImagePath":"\/System\/Library\/PrivateFrameworks\/SkyLight.framework\/Versions\/A\/Resources\/WindowServer","senderImagePath":"\/System\/Library\/Frameworks\/QuartzCore.framework\/Versions\/A\/QuartzCore","timestamp":"2026-11-26 04:14:55.319344-0600","eventMessage":"Display 1 commitBrightness","processID":640}
    """#

private func event(_ message: String, of pid: pid_t, in year: Int) -> String {
    [("2026", String(year)), ("Display 1 commitBrightness", message), ("640}", "\(pid)}")].reduce(record) { event, change in event.replacingOccurrences(of: change.0, with: change.1) }
}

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
        expectNoDifference(encoded["processIdentifier"], .integer(640))
        expectNoDifference(encoded["process"], .string("WindowServer"))
        expectNoDifference(encoded["sender"], .string("QuartzCore"))
        expectNoDifference(encoded["category"], .string("Brightness"))
        expectNoDifference(encoded["subsystem"], .string("com.apple.coreanimation"))
        expectNoDifference(encoded["composedMessage"], .string("Display 1 commitBrightness"))
    }

    @Test func followTellsAReaderThatMessagesWereDropped() throws {
        let streamed = ["Filtering the log data using \"process == 640\"", record, "=== Messages dropped during live streaming (use `log show` to see what they were)", ""]
        expectNoDifference(try streamed.compactMap { line in try LogEntry.Update(streamed: line) }.map(\.message), ["Display 1 commitBrightness", nil])
    }

    @Test(arguments: [([LogEntry.Level.debug, .info, .notice], "debug"), ([.notice, .info], "info"), ([.notice, .fault], "default")]) func streamsTheMostVerboseLevelRequested(
        levels: [LogEntry.Level], expected: String
    ) { expectNoDifference(LogEntry.Filter.matching(levels: Set(levels)).streamedLevel, expected) }

    @Test(.timeLimit(.minutes(1))) func messagesOfAnotherProcessOrPastTheEndOfItsOwnAreLeftOut() async throws {
        let input = try OwnedPipe()
        let (process, exit) = try ProcessInstance.spawn(executable: "/bin/sh", arguments: ["-c", "read -r hold"], input: input.reader)
        defer {
            input.close()
            _ = await exit.wait()
        }
        let year = Calendar(identifier: .gregorian).component(.year, from: process.startDate)
        let (events, streamed) = AsyncStream<String>.makeStream()
        [("other", process.pid + 1, year + 1), ("earlier", process.pid, year - 1), ("own", process.pid, year + 1), ("late", process.pid, year + 1)].forEach { message, pid, year in
            streamed.yield(event(message, of: pid, in: year))
        }
        streamed.finish()
        var messages: [String?] = []
        try await LogEntry.consume(events, from: .process(process)) { update async throws(ProcessError) in
            messages.append(update.message)
            input.close()
            _ = await exit.wait()
        }
        expectNoDifference(messages, ["own"])
    }

    @Test(arguments: [1, 3, 10]) func historyStopsAtItsLimitAcrossEmptyAndPartialPages(limit: Int) throws {
        let start = Date.testEpoch
        let rows = [-1, 0, 1, 6, 7].map { offset in
            LogEntry(date: start.addingTimeInterval(Double(offset)), level: .error, processIdentifier: 42, process: "Editor", sender: "Editor", subsystem: "", category: "", composedMessage: "")
        }
        var pages: [ClosedRange<Double>] = []
        var boundaries: [Date] = []
        let entries = try LogEntry.newest(limit, since: start, until: start.addingTimeInterval(8), over: .seconds(2)) { lower, upper in
            pages.append(lower.timeIntervalSince(start)...(upper?.timeIntervalSince(start) ?? 8))
            let visible = rows.filter { row in row.date >= lower && row.date < (upper ?? .distantFuture) }
            boundaries.append(contentsOf: visible.map(\.date))
            return visible
        }
        expectNoDifference(entries.map(\.date), [7, 6, 1, 0].prefix(limit).map { offset in start.addingTimeInterval(offset) })
        expectNoDifference(pages, limit == 1 ? [6...8] : [6...8, 2...6, 0...2])
        #expect(Set(boundaries).count == boundaries.count)
        #expect(boundaries.count { $0 == start.addingTimeInterval(6) } == 1)
    }
}
