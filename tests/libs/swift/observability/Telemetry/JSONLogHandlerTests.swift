internal import CustomDump
internal import Encoding
internal import Files
internal import Foundation
internal import InMemoryLogging
internal import Logging
internal import OTel
internal import Synchronization
internal import Telemetry
internal import Testing
internal import struct os.OSLogType

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct JSONLogHandlerTests {
    @Test
    func leavesFilteredErrorsUnevaluatedWhenBothRecordAndUnifiedSinksRefuseThem() {
        let metadataReads = Mutex(0)
        let export = InMemoryLogHandler()
        let label = String(reflecting: Self.self)
        let handler = JSONLogHandler(
            label: label,
            to: (nil, export, nil),
            filter: LogFilter(roots: [Self.self], rules: .init(level: .critical)),
            resource: ["service.name": "tests"],
            trace: .default,
            metadataProvider: .init {
                metadataReads.withLock { reads in reads += 1 }
                return [:]
            },
            unifiedLog: { _, _ in .init(isEnabled: { _ in false }, write: { _, _, _, _ in Issue.record("Filtered log was written") }) },
        )
        handler.log(event: .init(level: .error, message: "discarded", error: CancellationError(), metadata: nil, source: nil, file: #fileID, function: #function, line: #line))
        expectNoDifference(metadataReads.withLock { $0 }, 0)
        #expect(export.entries.isEmpty)
    }

    @Test
    func writesAnOpenTelemetryRecordAndExportsPrivateFieldsMasked() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer {
            do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
        }
        let file = RotatingFile(folder.appending(component: "records.log"))
        let export = InMemoryLogHandler()
        var terminal = InMemoryLogHandler()
        terminal.logLevel = .warning
        let label = String(reflecting: Self.self)
        let handler = JSONLogHandler(label: label, to: (file, export, terminal), filter: LogFilter(roots: []), resource: ["service.name": "tests"], trace: .default)
        var logger = Logging.Logger(label: label) { _ in handler }
        logger.logLevel = .trace
        logger.info("opened", metadata: ["trace_id": "4bf92f3577b34da6", "span_id": "00f067aa0ba902b7", "count": .stringConvertible(3), "path": "/Users/a/b", "tool": "\("view", privacy: .public)"])
        let lines = try String(decoding: Data(contentsOf: file.url), as: UTF8.self).split(separator: "\n").map { line in try JSONDecoder().decode([String: JSONValue].self, from: Data(line.utf8)) }
        let expected: [[String: JSONValue]] = [
            [
                "severity_text": .string("INFO"), "severity_number": .integer(9), "body": .string("opened"), "scope": .string(label), "trace_id": .string("4bf92f3577b34da6"),
                "span_id": .string("00f067aa0ba902b7"), "attributes": .object(["count": .integer(3), "path": .string("/Users/a/b"), "tool": .string("view")]),
                "resource": .object(["service.name": .string("tests")]),
            ]
        ]
        expectNoDifference(lines.map { line in line.filter { key, _ in key != "timestamp" } }, expected)
        let exported: [Logging.Logger.Metadata] = [["count": .stringConvertible(3), "path": "<private>", "tool": "view"]]
        expectNoDifference(export.entries.map(\.metadata).map { metadata in metadata.mapValues(\.description) }, exported.map { metadata in metadata.mapValues(\.description) })
        expectNoDifference(terminal.entries.count, 0)
    }

    @Test
    func writesEachLineToTheUnifiedLogUnderItsServiceWithItsPublicFieldsInTheClear() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer {
            do { if try folder.checkResourceIsReachable() { try FileManager.default.removeItem(at: folder) } } catch CocoaError.fileReadNoSuchFile {} catch { Issue.record(error) }
        }
        let service = "\(String(reflecting: Self.self)).\(UUID().uuidString)"
        let label = String(reflecting: Self.self)
        let file = RotatingFile(folder.appending(component: "records.log"))
        let logged = Mutex<[(subsystem: String?, category: String, level: OSLogType, message: String, publicFields: String, privateFields: String)]>([])
        let handler = JSONLogHandler(
            label: label,
            to: (file, nil, nil),
            filter: LogFilter(roots: []),
            resource: ["service.name": .string(service)],
            trace: .default,
            unifiedLog: { subsystem, category in
                UnifiedLogSink(
                    isEnabled: { type in type == .default || type == .error || type == .fault },
                    write: { level, message, publicFields, privateFields in
                        logged.withLock { entries in entries.append((subsystem, category, level, message, publicFields, privateFields)) }
                    },
                )
            },
        )
        let logger = Logging.Logger(label: label) { _ in handler }
        logger.notice("dropped", metadata: ["count": .stringConvertible(3), "path": "/Users/a/b", "tool": "\("view", privacy: .public)"])
        let entries = logged.withLock { entries in entries }
        expectNoDifference(entries.map(\.subsystem), [service])
        expectNoDifference(entries.map(\.category), [label])
        expectNoDifference(entries.map(\.level), [.default])
        expectNoDifference(entries.map { entry in "\(entry.message)\(entry.publicFields)" }, ["dropped count=3 tool=view"])
        expectNoDifference(entries.map(\.privateFields), [" path=/Users/a/b"])
    }

    @Test
    func recordsErrorCauseChainsCappedAtDepthTwoViaErrorCauseWalker() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer {
            do { if try folder.checkResourceIsReachable() { try FileManager.default.removeItem(at: folder) } } catch CocoaError.fileReadNoSuchFile {} catch { Issue.record(error) }
        }
        let depth3 = NSError(domain: "Depth", code: 3, userInfo: [NSLocalizedDescriptionKey: "depth-three"])
        let depth2 = NSError(domain: "Depth", code: 2, userInfo: [NSLocalizedDescriptionKey: "depth-two", NSUnderlyingErrorKey: depth3])
        let depth1 = NSError(domain: "Depth", code: 1, userInfo: [NSLocalizedDescriptionKey: "depth-one", NSUnderlyingErrorKey: depth2])
        let root = NSError(domain: "Depth", code: 0, userInfo: [NSLocalizedDescriptionKey: "depth-zero", NSUnderlyingErrorKey: depth1])

        let export = InMemoryLogHandler()
        let label = String(reflecting: Self.self)
        let file = RotatingFile(folder.appending(component: "errors.log"))
        let handler = JSONLogHandler(label: label, to: (file, export, nil), filter: LogFilter(roots: []), resource: ["service.name": "tests"], trace: .default)
        let logger = Logging.Logger(label: label) { _ in handler }
        logger.warning("step failed", error: root)

        let entry = try #require(export.entries.first)
        expectNoDifference(entry.metadata["exception.message"]?.description, "depth-zero")
        let stacktrace = try #require(entry.metadata["exception.stacktrace"]?.description)
        #expect(stacktrace.contains("Caused by Depth 1: depth-one"))
        #expect(stacktrace.contains("Caused by Depth 2: depth-two"))
        #expect(!stacktrace.contains("Caused by Depth 3"))
    }
}
