internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Processes
internal import TestSupport
internal import Testing

@testable internal import Hosting

// --- [CONSTANTS] -----------------------------------------------------------------------

private let spellings: [(captured: String, launched: String, capture: Date, launch: Date)] = [
    (
        captured: "2026-11-30 16:55:31.5007 -0600", launched: "2026-11-30 16:53:26.2509 -0600", capture: Date(timeIntervalSince1970: 1_796_079_331.5007),
        launch: Date(timeIntervalSince1970: 1_796_079_206.2509)
    ), (captured: "2026-11-29 19:27:34 -0600", launched: "2026-11-28 21:53:37 -0600", capture: Date(timeIntervalSince1970: 1_796_002_054), launch: Date(timeIntervalSince1970: 1_795_924_417))
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.temporaryDirectory, .timeLimit(.minutes(1))) struct CrashReportTests {
    let folder: URL

    init() throws { folder = try #require(TemporaryDirectory.current) }

    @Test(arguments: spellings) func readsTheCaptureAndLaunchInstantsInEachSpellingCrashReportersWrite(captured: String, launched: String, capture: Date, launch: Date) throws {
        let file = folder.appending(component: "Probe-2026-11-30.ips")
        try Data(
            """
            {"bug_type":"309","timestamp":"2026-12-01 01:00:00.00 +0000"}
            {
              "pid": 9817,
              "procPath": "/Applications/Probe.app/Contents/MacOS/Probe",
              "captureTime": "\(captured)",
              "procLaunch": "\(launched)"
            }
            """.utf8
        ).write(to: file)
        let report: CrashReport = try #require(try CrashReport(file))
        let reportedLaunch = try #require(report.launched)
        #expect(abs(report.date.timeIntervalSince(capture)) < 0.000_001)
        #expect(abs(reportedLaunch.timeIntervalSince(launch)) < 0.000_001)
    }

    @Test func matchesTheLaunchInstantEvenWhenTwoProcessesReuseAPIDWithinASecond() throws {
        let file = folder.appending(component: "Launch.ips")
        let process = try #require(ProcessInstance(rawValue: "42@1796079206250942"))
        let atResolutionBoundary = try #require(ProcessInstance(rawValue: "42@1796079206251000"))
        let reused = try #require(ProcessInstance(rawValue: "42@1796079206300000"))
        let differentPID = try #require(ProcessInstance(rawValue: "63@1796079206250942"))
        try CrashReportFixture.write(to: file, pid: process.pid, captured: "2026-11-30 16:55:31.5007 -0600", launched: "2026-11-30 16:53:26.2509 -0600")
        let report = try #require(try CrashReport(file))
        #expect(report.isWritten(by: process))
        #expect(!report.isWritten(by: atResolutionBoundary))
        #expect(!report.isWritten(by: reused))
        #expect(!report.isWritten(by: differentPID))

        let noLaunch = folder.appending(component: "NoLaunch.ips")
        try CrashReportFixture.write(to: noLaunch, pid: process.pid, captured: "2026-11-30 16:55:31.5007 -0600")
        let missingLaunch = try #require(try CrashReport(noLaunch))
        #expect(!missingLaunch.isWritten(by: process))
    }

    @Test func distinguishesAProcessFromAReuseOfItsPIDAfterALegacyHang() throws {
        let file = folder.appending(component: "Worker.hang")
        try Data(
            """
            Date/Time:        2025-01-01 00:00:01.241 +0000
            End time:         2025-01-01 00:00:01.241 +0000
            Command:          Worker
            Path:             /Applications/Worker.app/Contents/MacOS/Worker
            Identifier:       com.example.worker
            PID:              637
            Event:            hang
            """.utf8
        ).write(to: file)
        let report = try #require(try CrashReport(file))
        let runningAtCapture = try #require(ProcessInstance(rawValue: "637@1735689601211000"))
        let reusedAfterCapture = try #require(ProcessInstance(rawValue: "637@1735689601271000"))
        #expect(report.kind == .hang)
        #expect(report.isWritten(by: runningAtCapture))
        #expect(!report.isWritten(by: reusedAfterCapture))
    }

    @Test func selectsNewestCrashCapturesAndLocalizesMalformedInput() throws {
        let cutoff = Date.testEpoch
        let generated = "2025-01-01 00:00:09.00 +0000"
        try [
            (pid: 101, time: "2025-01-01 00:00:00.0000 +0000", modified: 4.0),
            (pid: 102, time: "2025-01-01 00:00:01.0000 +0000", modified: 3.0),
            (pid: 103, time: "2025-01-01 00:00:02.0000 +0000", modified: 0.0),
            (pid: 104, time: "2024-12-31 23:59:59.0000 +0000", modified: 9.0)
        ].forEach { row in
            try CrashReportFixture.write(
                to: folder.appending(component: "\(row.pid).ips"), pid: pid_t(row.pid), captured: row.time, generated: generated,
                modifiedAt: cutoff.addingTimeInterval(row.modified))
        }
        try CrashReportFixture.write(
            to: folder.appending(component: "Simulated.ips"), pid: 105, captured: "2025-01-01 00:00:03.0000 +0000", isSimulated: true,
            modifiedAt: cutoff.addingTimeInterval(5))
        try [
            ("MalformedHeader.ips", #"{"bug_type":309}"#),
            ("MalformedBody.ips", "{\"bug_type\":\"309\"}\n{"),
            ("MalformedTime.ips", "{\"bug_type\":\"309\"}\n{\"pid\":106,\"captureTime\":\"2025-01-01 00:00:03.0000 +0000 invalid\"}"),
            ("Stackshot.ips", "{\"bug_type\":\"288\"}\n{\"snapshot\":[]}")
        ].forEach { name, contents in
            let file = folder.appending(component: name)
            try Data(contents.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: cutoff], ofItemAtPath: file.path(percentEncoded: false))
        }

        let found = CrashReport.reports(since: cutoff, limit: 2, in: [folder]) { _ in true }
        expectNoDifference(found.reports.map(\.pid), [103, 102])
        let all = CrashReport.reports(since: cutoff, in: [folder]) { _ in true }
        expectNoDifference(all.reports.map(\.pid), [103, 102, 101])
        let malformed: [String] = found.failures.compactMap { failure in
            failure.reason[case: \.at].flatMap { file, cause in cause.reason.is(\.decoding) ? file.lastPathComponent : nil }
        }
        expectNoDifference(malformed.sorted(), ["MalformedBody.ips", "MalformedHeader.ips", "MalformedTime.ips"])
        #expect(found.failures.count == malformed.count)
    }

    @Test func absentReportExpiresAtTheRequestedDeadline() async throws {
        let process = try #require(ProcessInstance(rawValue: "42@123456"))
        let clock = ScheduledClock()
        let error = await #expect(throws: HostingError.self) { try await CrashReport.first(writtenBy: process, since: .testEpoch, within: .seconds(5), in: folder, clock: clock) }
        expectNoDifference(error?.reason[case: \.timedOut], .seconds(5))
    }
}
