internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import TestSupport
internal import Testing
internal import TestingSupport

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

    @Test func scansMatchingCrashReportsEncodesThemAsJSONAndReportsCorruptFiles() throws {
        let bundle = try makeFixtureBundle(named: "Probe", identifier: "com.rasm.probe")
        let executable = try #require(bundle.executablePath)
        let bundleID = try #require(bundle.bundleIdentifier)
        let reportsDirectory = folder.appending(component: "Reports", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: reportsDirectory, withIntermediateDirectories: true)

        try CrashReportFixture(pid: 4242, executable: executable, bundleIdentifier: bundleID).write(to: reportsDirectory.appending(component: "Match.ips"))
        try CrashReportFixture(pid: 9999, executable: "/Applications/Other.app/Contents/MacOS/Other").write(to: reportsDirectory.appending(component: "Other.ips"))
        try CrashReportFixture.write(body: Data("not json".utf8), to: reportsDirectory.appending(component: "Corrupt.ips"))

        let scanAt = Date(timeIntervalSince1970: 1_796_079_400)
        let monitor = CrashReportMonitor(directories: [reportsDirectory])
        let scan = monitor.scan(since: Date(timeIntervalSince1970: 1_796_079_000), now: scanAt, bundle: bundle)

        expectNoDifference(scan.scannedAt, scanAt)
        expectNoDifference(scan.reports.map(\.report.pid), [4242])
        let encoded = try scan.reports[0].json.get()
        let decoded = try JSONDecoder().decode([String: JSONValue].self, from: Data(encoded.utf8))
        expectNoDifference(decoded["pid"], .integer(4242))
        expectNoDifference(scan.failures.count, 1)
        expectNoDifference(scan.failures.first?.reason[case: \.at]?.1.reason.is(\.decoding), true)
    }
}
