internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory, .timeLimit(.minutes(1))) struct CrashReportMonitorTests {
    let folder: URL

    init() throws { folder = try #require(TemporaryDirectory.current) }

    private func makeFixtureBundle(named name: String, identifier: String) throws -> Bundle {
        let bundleURL = folder.appending(component: "\(name).app", directoryHint: .isDirectory)
        let contents = bundleURL.appending(component: "Contents", directoryHint: .isDirectory)
        let macOS = contents.appending(component: "MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: String] = ["CFBundleExecutable": name, "CFBundleIdentifier": identifier, "CFBundleName": name, "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appending(component: "Info.plist"))
        try Data().write(to: macOS.appending(component: name))
        return try #require(Bundle(url: bundleURL))
    }

    @Test func scansOnlyReportsWithAnIdentifiableExecutable() throws {
        let bundle = try makeFixtureBundle(named: "Probe", identifier: "com.example.probe")
        let executable = try #require(bundle.executablePath)
        let bundleID = try #require(bundle.bundleIdentifier)
        let reportsDirectory = folder.appending(component: "Reports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)

        let cutoff = Date.testEpoch
        let visibleRoot = bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let visiblePrefix = visibleRoot.path(percentEncoded: false)
        let otherPrefix = visibleRoot.deletingLastPathComponent().appending(component: "DifferentInstallation").path(percentEncoded: false)
        let suffix = "Probe.app/Contents/MacOS/Probe"
        let redacted = "\(visiblePrefix)/*/\(suffix)"
        let otherBundleID = "com.example.other"
        let rows: [(name: String, pid: pid_t, path: String, identifier: String?, captured: String)] = [
            ("Exact", 4242, executable, nil, "2025-01-01 00:00:01.0000 +0000"),
            ("Redacted", 4243, redacted, bundleID, "2025-01-01 00:00:02.0000 +0000"),
            ("ConflictingExact", 4244, executable, otherBundleID, "2025-01-01 00:00:03.0000 +0000"),
            ("WrongBundle", 4245, redacted, otherBundleID, "2025-01-01 00:00:04.0000 +0000"),
            ("MissingBundle", 4246, redacted, nil, "2025-01-01 00:00:05.0000 +0000"),
            ("OtherExecutable", 4247, "\(visiblePrefix)/*/Probe.app/Contents/MacOS/Helper", bundleID, "2025-01-01 00:00:06.0000 +0000"),
            ("MissingSuffix", 4248, "\(visiblePrefix)/*", bundleID, "2025-01-01 00:00:07.0000 +0000"),
            ("OtherLocation", 4251, "\(otherPrefix)/*/\(suffix)", bundleID, "2025-01-01 00:00:10.0000 +0000")
        ]
        try rows.forEach { row in
            try CrashReportFixture.write(
                to: reportsDirectory.appending(component: "\(row.name).ips"), pid: row.pid, captured: row.captured, executable: row.path, bundleIdentifier: row.identifier,
                modifiedAt: cutoff)
        }
        try [
            (
                "MetadataIdentity",
                """
                {"bug_type":"309","bundleID":"\(bundleID)"}
                {"pid":4249,"captureTime":"2025-01-01 00:00:08.0000 +0000","procPath":"\(redacted)"}
                """
            ),
            (
                "ContradictoryIdentity",
                """
                {"bug_type":"309","bundleID":"\(otherBundleID)"}
                {"pid":4250,"captureTime":"2025-01-01 00:00:09.0000 +0000","procPath":"\(redacted)","bundleInfo":{"CFBundleIdentifier":"\(bundleID)"}}
                """
            )
        ].forEach { name, contents in
            let file = reportsDirectory.appending(component: "\(name).ips")
            try Data(contents.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: cutoff], ofItemAtPath: file.path(percentEncoded: false))
        }

        let scanAt = cutoff.addingTimeInterval(30)
        let monitor = CrashReportMonitor(directories: [reportsDirectory])
        let scan = monitor.scan(since: cutoff, now: scanAt, bundle: bundle)
        let initial = monitor.scan(since: nil, now: scanAt, bundle: bundle)

        expectNoDifference(scan.scannedAt, scanAt)
        #expect(initial.reports.isEmpty)
        expectNoDifference(scan.reports.map(\.report.url.lastPathComponent), ["MetadataIdentity.ips", "Redacted.ips", "Exact.ips"])
        let failure = try #require(scan.failures.first?.reason[case: \.at])
        #expect(scan.failures.count == 1)
        #expect(failure.0.lastPathComponent == "ContradictoryIdentity.ips")
        #expect(failure.1.reason.is(\.decoding))
        let encoded = try #require(scan.reports.first { $0.report.pid == 4243 }).json.get()
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(encoded.utf8))
        expectNoDifference(decoded["pid"], .integer(4243))
        expectNoDifference(decoded["executable"], .string(redacted))
        expectNoDifference(decoded["bundleIdentifier"], .string(bundleID))
    }
}
