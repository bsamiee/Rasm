internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing
internal import TestingSupport

@testable internal import Hosting

// --- [CONSTANTS] -----------------------------------------------------------------------

private let spellings: [(captured: String, launched: String, capture: Date, launch: Date)] = [
    (
        captured: "2026-11-30 16:55:31.5000 -0600", launched: "2026-11-30 16:53:26.2500 -0600", capture: Date(timeIntervalSince1970: 1_796_079_331.5),
        launch: Date(timeIntervalSince1970: 1_796_079_206.25)
    ), (captured: "2026-11-29 19:27:34 -0600", launched: "2026-11-28 21:53:37 -0600", capture: Date(timeIntervalSince1970: 1_796_002_054), launch: Date(timeIntervalSince1970: 1_795_924_417))
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory, .timeLimit(.minutes(1))) struct CrashReportTests {
    let folder: URL

    init() throws { folder = try #require(TemporaryDirectory.current) }

    @Test(arguments: spellings) func readsTheCaptureAndLaunchInstantsInEachSpellingCrashReportersWrite(captured: String, launched: String, capture: Date, launch: Date) throws {
        let file = folder.appending(component: "Probe-2026-11-30.ips")
        try CrashReportFixture(pid: 9817, executable: "/Applications/Probe.app/Contents/MacOS/Probe", captured: captured, launched: launched).write(to: file)
        let report: CrashReport = try #require(try CrashReport(file))
        expectNoDifference(report.date, capture)
        expectNoDifference(report.launched, launch)
    }

    @Test func filtersReportsByTimeAndReportsCorruptFilesAsHostingError() throws {
        try CrashReportFixture(pid: 101, executable: "/Applications/Probe.app/Contents/MacOS/Probe").write(to: folder.appending(component: "Valid.ips"))
        try CrashReportFixture.write(body: Data("{bad-json".utf8), to: folder.appending(component: "Corrupt.ips"))
        try CrashReportFixture(pid: 102, isSimulated: true).write(to: folder.appending(component: "Simulated.ips"))

        let found = CrashReport.reports(since: Date(timeIntervalSince1970: 1_796_079_000), in: [folder]) { _ in true }
        expectNoDifference(found.reports.map(\.pid), [101])
        expectNoDifference(found.failures.count, 1)
        expectNoDifference(found.failures.first?.reason[case: \.at]?.1.reason.is(\.decoding), true)
    }

    @Test func firstTimesOutDeterministicallyOnImmediateClock() async throws {
        let current = try ProcessInstance.current()
        let clock = ImmediateClock()
        let error = await #expect(throws: HostingError.self) {
            try await CrashReport.first(writtenBy: current, since: Date(timeIntervalSinceReferenceDate: 0), within: .seconds(5), in: folder, clock: clock)
        }
        expectNoDifference(error?.reason[case: \.timedOut], .seconds(5))
    }
}
