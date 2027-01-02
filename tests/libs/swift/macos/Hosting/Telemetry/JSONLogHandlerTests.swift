internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import InMemoryLogging
internal import Logging
internal import Processes
internal import TestSupport
internal import Testing

internal import struct os.OSLogType

// --- [FIXTURES] ------------------------------------------------------------------------

private let acceptances: [(level: Logging.Logger.Level, stated: Logging.Logger.Level?, isUnified: Bool, reads: Int, exported: Int, unified: Int)] = [
    (.notice, nil, true, 1, 0, 1), (.notice, .warning, true, 0, 0, 0), (.notice, nil, false, 0, 0, 0), (.notice, .notice, false, 1, 1, 0), (.warning, nil, false, 1, 1, 0)
]

private func handler(
    file: RotatingFile? = nil, export: InMemoryLogHandler? = nil, terminal: InMemoryLogHandler? = nil, level: Logging.Logger.Level = .trace, metadata: Logging.Logger.MetadataProvider? = nil,
    configuration: JSONLogHandler.Configuration = .init(), unified: @Sendable (String?, String) -> UnifiedLogSink = { _, _ in .init(isEnabled: { _ in false }, write: { _, _, _, _ in }) }
) -> JSONLogHandler {
    JSONLogHandler(
        label: "Fixture.Quota", to: (file, export, terminal), filter: LogFilter(roots: [], rules: .init(others: level)), resource: ["service.name": "\("tests", privacy: .public)"],
        metadataProvider: metadata, configuration: configuration, unifiedLog: unified)
}

private func records(_ text: String) throws -> [[String: JSONValue]] { try text.split(separator: "\n").map { line in try JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8)) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct JSONLogHandlerTests {
    @Test(arguments: acceptances) func readsMetadataOnlyForASinkThatTakesTheRecord(level: Logging.Logger.Level, stated: Logging.Logger.Level?, isUnified: Bool, reads: Int, exported: Int, unified: Int)
    {
        let (read, written, export) = (Recorded<Void>(), Recorded<String>(), InMemoryLogHandler())
        let provider = Logging.Logger.MetadataProvider {
            read.append(())
            return [:]
        }
        let defaults = handler(export: export, level: .warning, metadata: provider) { _, _ in UnifiedLogSink(isEnabled: { _ in isUnified }, write: { _, message, _, _ in written.append(message) }) }
        let configured =
            stated.map { level in
                var copy = defaults
                copy.logLevel = level
                return copy
            } ?? defaults
        configured.log(event: .init(level: level, message: "quota", error: nil, metadata: nil, source: nil, file: #fileID, function: #function, line: #line))
        expectNoDifference([read.elements.count, export.entries.count, written.elements.count], [reads, exported, unified])
    }

    @Test func writesAnOpenTelemetryRecordAndExportsPrivateFieldsMasked() throws {
        let file = try RotatingFile(TemporaryFolder.current.url.appending(component: "records.log"))
        let export = InMemoryLogHandler()
        var terminal = InMemoryLogHandler()
        terminal.logLevel = .warning
        let handler = handler(file: file, export: export, terminal: terminal, configuration: .init(includesPrivateMetadataInFiles: true))
        Logging.Logger(label: "") { _ in handler }.info(
            "opened", metadata: ["trace_id": "4bf92f3577b34da6", "span_id": "00f067aa0ba902b7", "count": .stringConvertible(3), "path": "/Users/a/b", "tool": "\("view", privacy: .public)"])
        let written = try records(String(contentsOf: file.url, encoding: .utf8)).map { record in record.filter { key, _ in key != "timestamp" } }
        expectNoDifference(
            written,
            [
                [
                    "severity_text": .string("INFO"), "severity_number": .integer(9), "body": .string("opened"), "scope": .string("Fixture.Quota"), "trace_id": .string("4bf92f3577b34da6"),
                    "span_id": .string("00f067aa0ba902b7"), "attributes": .object(["count": .integer(3), "path": .string("/Users/a/b"), "tool": .string("view")]),
                    "resource": .object(["service.name": .string("tests")])
                ]
            ])
        expectNoDifference(export.entries.map { entry in entry.metadata.mapValues(\.description) }, [["count": "3", "path": "<private>", "tool": "view"]])
        expectNoDifference(terminal.entries, [])
    }

    @Test func ordinaryFilesExcludePrivateActivityAndIdentifiers() throws {
        let file = try RotatingFile(TemporaryFolder.current.url.appending(component: "records.log"))
        let recorder = handler(file: file)
        Logging.Logger(label: "") { _ in recorder }.info("playback", metadata: ["title": "Song", "trace_id": "private", "category": "\("audio", privacy: .public)"])
        let record = try #require(records(String(contentsOf: file.url, encoding: .utf8)).first)
        expectNoDifference(record["attributes"]?["title"], .string("<private>"))
        expectNoDifference(record["attributes"]?["category"], .string("audio"))
        #expect(record["trace_id"] == nil)
    }

    @Test func tellsTheUnifiedLogWhichFieldsArePublic() {
        let written = Recorded<[String]>()
        let handler = handler { subsystem, category in
            UnifiedLogSink(
                isEnabled: { type in type == .default }, write: { _, message, publicFields, privateFields in written.append([subsystem ?? "", category, message, publicFields, privateFields]) })
        }
        Logging.Logger(label: "") { _ in handler }.notice("dropped", metadata: ["count": .stringConvertible(3), "path": "/Users/a/b", "tool": "\("view", privacy: .public)"])
        expectNoDifference(written.elements, [["tests", "Fixture.Quota", "dropped", " count=3 tool=view", " path=/Users/a/b"]])
    }

    @Test(arguments: [(HostingError.process(.timedOut(.seconds(5))), "Caused by ProcessError timedOut"), (.source(URLError(.timedOut)), "Caused by NSURLErrorDomain -1001")])
    func namesACauseByItsCaseSoThatASavedLogKeepsItsMeaning(error: HostingError, cause: String) throws {
        let file = try RotatingFile(TemporaryFolder.current.url.appending(component: "records.log"))
        let export = InMemoryLogHandler()
        let handler = handler(file: file, export: export)
        Logging.Logger(label: "") { _ in handler }.warning("step failed", error: error)
        let written = try records(String(contentsOf: file.url, encoding: .utf8)).map { record in record["attributes"]?["exception.stacktrace"]?.string }
        expectNoDifference(written, [cause])
        expectNoDifference(export.entries.map { entry in entry.metadata["exception.stacktrace"]?.description }, [cause])
    }

    @Test func aLogFileThatCannotOpenLeavesItsRecordMaskedOnStandardError() async throws {
        let blocker = try TemporaryFolder.current.url.appending(component: "not-a-directory")
        try Data("occupied".utf8).write(to: blocker)
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) { [target = blocker.appending(component: "records.log") as URL] in
            let export = InMemoryLogHandler()
            let handler = handler(file: RotatingFile(target), export: export)
            Logging.Logger(label: "") { _ in handler }.warning("blocked", metadata: ["secret": "/private/path", "kind": "\("probe", privacy: .public)"])
            expectNoDifference(export.entries.map(\.message), ["blocked"])
        }
        let written = try records(String(decoding: #require(result?.standardErrorContent), as: UTF8.self))
        expectNoDifference(written.map { record in record["body"] }, [.string("blocked")])
        let attributes = written.first?["attributes"]
        expectNoDifference([attributes?["secret"], attributes?["kind"]], [.string("<private>"), .string("probe")])
        #expect(attributes?["log.file.error"] != nil)
    }
}
