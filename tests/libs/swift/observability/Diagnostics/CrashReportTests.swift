internal import CasePathsCore
internal import Clocks
internal import CustomDump
internal import Errors
internal import Foundation
internal import Processes
internal import Testing

@testable internal import Diagnostics

// --- [CONSTANTS] -----------------------------------------------------------------------

private let spellings: [(captured: String, launched: String, capture: Date, launch: Date)] = [
    (
        captured: "2026-11-30 16:55:31.5000 -0600", launched: "2026-11-30 16:53:26.2500 -0600",
        capture: Date(timeIntervalSince1970: 1_796_079_331.5), launch: Date(timeIntervalSince1970: 1_796_079_206.25),
    ),
    (
        captured: "2026-11-29 19:27:34 -0600", launched: "2026-11-28 21:53:37 -0600",
        capture: Date(timeIntervalSince1970: 1_796_002_054), launch: Date(timeIntervalSince1970: 1_795_924_417),
    ),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
final class CrashReportTests {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString).resolvingSymlinksInPath()

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    deinit {
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
    }

    @Test(arguments: spellings)
    func readsTheCaptureAndLaunchInstantsInEachSpellingCrashReportersWrite(captured: String, launched: String, capture: Date, launch: Date) throws {
        let file = folder.appending(component: "Probe-2026-11-30.ips")
        let body = #"{"pid":9817,"captureTime":"\#(captured)","procLaunch":"\#(launched)","procPath":"/Applications/Probe.app/Contents/MacOS/Probe"}"#
        let written: String = #"{"bug_type":"309"}"# + "\n" + body
        try Data(written.utf8).write(to: file)
        let report: CrashReport = try #require(try CrashReport(file))
        expectNoDifference(report.date, capture)
        expectNoDifference(report.launched, launch)
    }

    @Test
    func filtersReportsByTimeAndReportsCorruptFilesAsDiagnosticError() throws {
        let valid = folder.appending(component: "Valid.ips")
        let validBody = #"{"pid":101,"captureTime":"2026-11-30 16:55:31.5000 -0600","procPath":"/Applications/Probe.app/Contents/MacOS/Probe"}"#
        let validText = #"{"bug_type":"309"}"# + "\n" + validBody
        try Data(validText.utf8).write(to: valid)

        let corrupt = folder.appending(component: "Corrupt.ips")
        try Data("{\"bug_type\":\"309\"}\n{bad-json".utf8).write(to: corrupt)

        let simulated = folder.appending(component: "Simulated.ips")
        let simulatedBody = #"{"pid":102,"captureTime":"2026-11-30 16:55:31.5000 -0600","isSimulated":1}"#
        let simulatedText = #"{"bug_type":"309"}"# + "\n" + simulatedBody
        try Data(simulatedText.utf8).write(to: simulated)

        let found = CrashReport.reports(since: Date(timeIntervalSince1970: 1_796_079_000), in: [folder]) { _ in true }
        expectNoDifference(found.reports.map(\.pid), [101])
        expectNoDifference(found.failures.count, 1)
        expectNoDifference(found.failures.first?.reason.is(\.malformed), true)
    }

    @Test
    func firstTimesOutDeterministicallyOnImmediateClock() async throws {
        let current = try ProcessInstance.current()
        let clock = ImmediateClock()
        let error = await #expect(throws: DomainError<DiagnosticReason>.self) {
            try await CrashReport.first(writtenBy: current, since: Date(timeIntervalSinceReferenceDate: 0), within: .seconds(5), in: folder, clock: clock)
        }
        expectNoDifference(error?.reason, .timedOut(.seconds(5)))
    }
}
