internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CrashReportMonitorTests {
    private let folder: URL
    private let bundle: Bundle

    init() throws {
        folder = try TemporaryFolder.current.url
        let app = folder.appending(component: "Probe.app", directoryHint: .isDirectory)
        let programs = app.appending(components: "Contents", "MacOS", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: programs, withIntermediateDirectories: true)
        try Data().write(to: programs.appending(component: "Probe"))
        try PropertyListEncoder().encode(["CFBundleExecutable": "Probe", "CFBundleIdentifier": "com.example.probe", "CFBundlePackageType": "APPL"]).write(
            to: app.appending(components: "Contents", "Info.plist"))
        bundle = try #require(Bundle(url: app))
    }

    private func write(_ name: String, pid: pid_t = 1, executable: String?, identifier: String? = nil, second: Double = 0) throws {
        try CrashReportFixture.write(
            to: folder.appending(component: "\(name).ips"), pid: pid, captured: "2025-01-01 00:00:01.0000 +0000", executable: executable, bundleIdentifier: identifier,
            modifiedAt: Date.testEpoch + second)
    }

    @Test func reportsTheCrashesOfThisInstallationAlone() throws {
        let exact = try #require(bundle.executablePath)
        let parent = bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        func hidden(_ root: URL, _ program: String) -> String { "\(root.path(percentEncoded: false))/*/Probe.app/Contents/MacOS/\(program)" }
        let elsewhere = parent.deletingLastPathComponent().appending(component: "Elsewhere", directoryHint: .isDirectory)
        let (probe, other) = ("com.example.probe", "com.example.other")
        let written: [(name: String, executable: String, identifier: String?)] = [
            ("Exact", exact, nil), ("Hidden", hidden(parent, "Probe"), probe), ("ExactOfAnother", exact, other), ("HiddenOfAnother", hidden(parent, "Probe"), other),
            ("HiddenOfNobody", hidden(parent, "Probe"), nil), ("Helper", hidden(parent, "Helper"), probe), ("HiddenToItsEnd", "\(parent.path(percentEncoded: false))/*", probe),
            ("Elsewhere", hidden(elsewhere, "Probe"), probe)
        ]
        try written.forEach { report in try write(report.name, executable: report.executable, identifier: report.identifier) }
        let scan = CrashReportMonitor(directories: [folder]).scan(since: .testEpoch, now: Date.testEpoch + 1, bundle: bundle)
        expectNoDifference(scan.reports.map { entry in entry.report.url.deletingPathExtension().lastPathComponent }.sorted(), ["Exact", "Hidden"])
    }

    @Test func aScanTakesUpWhereTheLastEndedAndReadsARepairedReport() throws {
        let monitor = CrashReportMonitor(directories: [folder])
        try write("First", pid: 10, executable: bundle.executablePath, second: 10)
        try write("Boundary", pid: 20, executable: bundle.executablePath, second: 20)
        let middle = folder.appending(component: "Middle.ips")
        try Data().write(to: middle)
        try FileManager.default.setAttributes([.modificationDate: Date.testEpoch + 15, .posixPermissions: 0], ofItemAtPath: middle.path(percentEncoded: false))
        let first = monitor.scan(since: Date.testEpoch + 10, now: Date.testEpoch + 20, bundle: bundle)
        expectNoDifference(first.reports.map(\.report.pid), [10])
        expectNoDifference(first.failures.count, 1)
        try FileManager.default.removeItem(at: middle)
        try write("Middle", pid: 15, executable: bundle.executablePath, second: 15)
        expectNoDifference(first.scannedAt, Date.testEpoch + 10)
        let second = monitor.scan(since: first.scannedAt, now: Date.testEpoch + 22, bundle: bundle, reported: first.reported)
        expectNoDifference(second.reports.map(\.report.pid).sorted(), [15, 20])
        expectNoDifference(second.failures.count, 0)
    }

    @Test func aFirstScanReportsNothingFromBeforeIt() throws {
        try write("Earlier", executable: bundle.executablePath)
        let scan = CrashReportMonitor(directories: [folder]).scan(since: nil, now: Date.testEpoch + 1, bundle: bundle)
        expectNoDifference(scan.reports.count, 0)
        expectNoDifference(scan.scannedAt, Date.testEpoch + 1)
    }
}
