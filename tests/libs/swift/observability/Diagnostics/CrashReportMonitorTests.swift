internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Errors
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

    private func makeFixtureBundle(named name: String, identifier: String) throws -> Bundle {
        let bundleURL = folder.appending(component: "\(name).app", directoryHint: .isDirectory)
        let contents = bundleURL.appending(component: "Contents", directoryHint: .isDirectory)
        let macOS = contents.appending(component: "MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: String] = [
            "CFBundleExecutable": name,
            "CFBundleIdentifier": identifier,
            "CFBundleName": name,
            "CFBundlePackageType": "APPL",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appending(component: "Info.plist"))
        try Data().write(to: macOS.appending(component: name))
        return try #require(Bundle(url: bundleURL))
    }

    @Test
    func scansMatchingCrashReportsEncodesThemAsJSONAndReportsCorruptFiles() throws {
        let bundle = try makeFixtureBundle(named: "Probe", identifier: "com.rasm.probe")
        let executable = try #require(bundle.executablePath)
        let bundleID = try #require(bundle.bundleIdentifier)
        let reportsDirectory = folder.appending(component: "Reports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)

        let matchingFile = reportsDirectory.appending(component: "Match.ips")
        let matchingBody: [String: JSONValue] = [
            "pid": .integer(4242),
            "captureTime": .string("2026-11-30 16:55:31.5000 -0600"),
            "procPath": .string(executable),
            "bundleInfo": .object(["CFBundleIdentifier": .string(bundleID)]),
        ]
        let header = Data("{\"bug_type\":\"309\"}\n".utf8)
        let bodyData = try JSONEncoder().encode(matchingBody)
        try (header + bodyData).write(to: matchingFile)

        let otherFile = reportsDirectory.appending(component: "Other.ips")
        let otherBody = #"{"pid":9999,"captureTime":"2026-11-30 16:55:31.5000 -0600","procPath":"/Applications/Other.app/Contents/MacOS/Other"}"#
        let otherContent = #"{"bug_type":"309"}"# + "\n" + otherBody
        try Data(otherContent.utf8).write(to: otherFile)

        let corruptFile = reportsDirectory.appending(component: "Corrupt.ips")
        try Data("{\"bug_type\":\"309\"}\nnot json".utf8).write(to: corruptFile)

        let scanAt = Date(timeIntervalSince1970: 1_796_079_400)
        let monitor = CrashReportMonitor(directories: [reportsDirectory])
        let scan = monitor.scan(since: Date(timeIntervalSince1970: 1_796_079_000), now: scanAt, bundle: bundle)

        expectNoDifference(scan.scannedAt, scanAt)
        expectNoDifference(scan.reports.map(\.report.pid), [4242])
        let encoded = try scan.reports[0].json.get()
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(encoded.utf8))
        expectNoDifference(decoded["pid"], .integer(4242))
        expectNoDifference(scan.failures.count, 1)
        expectNoDifference(scan.failures.first?.reason.is(\.malformed), true)
    }
}
