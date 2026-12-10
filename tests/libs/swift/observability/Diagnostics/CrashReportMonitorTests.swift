internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import Testing

@testable internal import Diagnostics

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
final class CrashReportMonitorTests {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString).resolvingSymlinksInPath()

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    deinit {
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
    }

    @Test
    func scansMatchingCrashReportsEncodesThemAsJSONAndReportsCorruptFiles() throws {
        let executable = try #require(Bundle.main.executablePath)
        let bundleID = Bundle.main.bundleIdentifier
        let matchingFile = folder.appending(component: "Match.ips")
        let matchingBody: [String: JSONValue] = [
            "pid": .integer(4242),
            "captureTime": .string("2026-11-30 16:55:31.5000 -0600"),
            "procPath": .string(executable),
            "bundleInfo": .object(bundleID.map { id in ["CFBundleIdentifier": .string(id)] } ?? [:]),
        ]
        let header = Data("{\"bug_type\":\"309\"}\n".utf8)
        let bodyData = try JSONEncoder().encode(matchingBody)
        try (header + bodyData).write(to: matchingFile)

        let otherFile = folder.appending(component: "Other.ips")
        let otherBody = #"{"pid":9999,"captureTime":"2026-11-30 16:55:31.5000 -0600","procPath":"/Applications/Other.app/Contents/MacOS/Other"}"#
        let otherContent = #"{"bug_type":"309"}"# + "\n" + otherBody
        try Data(otherContent.utf8).write(to: otherFile)

        let corruptFile = folder.appending(component: "Corrupt.ips")
        try Data("{\"bug_type\":\"309\"}\nnot json".utf8).write(to: corruptFile)

        let scanAt = Date(timeIntervalSince1970: 1_796_079_400)
        let monitor = CrashReportMonitor(directories: [folder])
        let scan = monitor.scan(since: Date(timeIntervalSince1970: 1_796_079_000), now: scanAt)

        expectNoDifference(scan.scannedAt, scanAt)
        expectNoDifference(scan.reports.map(\.report.pid), [4242])
        let encoded = try scan.reports[0].json.get()
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(encoded.utf8))
        expectNoDifference(decoded["pid"], .integer(4242))
        expectNoDifference(scan.failures.count, 1)
        expectNoDifference(scan.failures.first?.reason.is(\.malformed), true)
    }
}
