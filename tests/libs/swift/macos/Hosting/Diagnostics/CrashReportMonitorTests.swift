internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder) struct CrashReportMonitorTests {
    let folder: URL
    let bundle: Bundle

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

    private func write(_ name: String, pid: pid_t = 1, executable: String?, identifier: String? = nil, at date: Date) throws {
        try CrashReportFixture.write(
            to: folder.appending(component: "\(name).ips"), pid: pid, captured: "2025-01-01 00:00:01.0000 +0000", executable: executable, bundleIdentifier: identifier, modifiedAt: date)
    }

    @Test func reportsTheCrashesOfThisInstallationAlone() throws {
        let exact = try #require(bundle.executablePath)
        let parent = bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let hidden = { (root: URL, program: String) in "\(root.path(percentEncoded: false))/*/Probe.app/Contents/MacOS/\(program)" }
        let elsewhere = parent.deletingLastPathComponent().appending(component: "Elsewhere", directoryHint: .isDirectory)
        let (probe, other) = ("com.example.probe", "com.example.other")
        let own: [String: (executable: String, identifier: String?)] = ["Exact": (exact, nil), "Hidden": (hidden(parent, "Probe"), probe)]
        let foreign: [String: (executable: String, identifier: String?)] = [
            "ExactOfAnother": (exact, other), "HiddenOfAnother": (hidden(parent, "Probe"), other), "HiddenOfNobody": (hidden(parent, "Probe"), nil), "Helper": (hidden(parent, "Helper"), probe),
            "HiddenToItsEnd": ("\(parent.path(percentEncoded: false))/*", probe), "Elsewhere": (hidden(elsewhere, "Probe"), probe)
        ]
        try own.merging(foreign) { own, _ in own }.forEach { name, report in try write(name, executable: report.executable, identifier: report.identifier, at: .testEpoch) }
        let scan = CrashReportMonitor(directories: [folder]).scan(since: .testEpoch, bundle: bundle)
        expectNoDifference(Set(scan.reports.map { entry in entry.report.url.deletingPathExtension().lastPathComponent }), Set(own.keys))
    }

    @Test func reportsEachCrashAfterTheFirstLaunchOnce() throws {
        let (monitor, launch) = (CrashReportMonitor(directories: [folder]), Date.testEpoch)
        try write("Before", pid: 1, executable: bundle.executablePath, at: launch)
        let first = monitor.scan(since: nil, now: launch.addingTimeInterval(1), bundle: bundle)
        try write("After", pid: 2, executable: bundle.executablePath, at: launch.addingTimeInterval(2))
        let second = monitor.scan(since: first.scannedAt, now: launch.addingTimeInterval(3), bundle: bundle)
        let third = monitor.scan(since: second.scannedAt, now: launch.addingTimeInterval(4), bundle: bundle)
        expectNoDifference([first, second, third].map { scan in scan.reports.map(\.report.pid) }, [[], [2], []])
    }
}
