internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Fixtures
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private let spellings: [(captured: String, launched: String, capture: Date, launch: Date)] = [
    (
        captured: "2026-11-30 16:55:31.5007 -0600", launched: "2026-11-30 16:53:26.2509 -0600", capture: Date(timeIntervalSince1970: 1_796_079_331.5007),
        launch: Date(timeIntervalSince1970: 1_796_079_206.2509)
    ), (captured: "2026-11-29 19:27:34 -0600", launched: "2026-11-28 21:53:37 -0600", capture: Date(timeIntervalSince1970: 1_796_002_054), launch: Date(timeIntervalSince1970: 1_795_924_417)),
    (captured: "2025-01-01 00:00:01 +0130", launched: "2024-12-31 23:59:59 +0130", capture: Date(timeIntervalSince1970: 1_735_684_201), launch: Date(timeIntervalSince1970: 1_735_684_199))
]

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct CrashReportTests {
    let folder: URL

    init() throws { folder = try TemporaryFolder.current.url }

    // --- [DECODING]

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
        let report: CrashReport = try #require(try CrashReport(contentsOf: file))
        let reportedLaunch = try #require(report.launched)
        #expect(abs(report.date.timeIntervalSince(capture)) < 0.000_001)
        #expect(abs(reportedLaunch.timeIntervalSince(launch)) < 0.000_001)
    }

    @Test(
        arguments: [
            ("com.example.a", nil, ["com.example.a"]), (nil, "com.example.a", ["com.example.a"]), ("com.example.a", "com.example.a", ["com.example.a"]), (nil, nil, [nil]),
            ("com.example.a", "com.example.b", [])
        ] as [(String?, String?, [String?])]) func readsTheIdentifierEitherHalfStatesAndRefusesHalvesThatDisagree(header: String?, body: String?, read: [String?]) throws
    {
        let metadata = header.map { identifier in #","bundleID":"\#(identifier)""# } ?? ""
        let details = body.map { identifier in #","bundleInfo":{"CFBundleIdentifier":"\#(identifier)"}"# } ?? ""
        try Data("{\"bug_type\":\"309\"\(metadata)}\n{\"pid\":7,\"captureTime\":\"2025-01-01 00:00:01.0000 +0000\"\(details)}".utf8).write(to: folder.appending(component: "Halves.ips"))
        let found = CrashReport.reports(in: [folder])
        expectNoDifference(found.reports.map(\.bundleIdentifier), read)
        expectNoDifference(found.failures.count, 1 - read.count)
    }

    @Test(arguments: [("true", []), ("1", []), ("false", [7]), ("0", [7])] as [(String, [pid_t])]) func omitsSimulationsWithoutRejectingTheirReports(flag: String, reported: [pid_t]) throws {
        let file = folder.appending(component: "Simulation.ips")
        try Data("{\"bug_type\":\"309\"}\n{\"pid\":7,\"captureTime\":\"2025-01-01 00:00:01 +0000\",\"isSimulated\":\(flag)}".utf8).write(to: file)
        let found = CrashReport.reports(in: [folder])
        expectNoDifference(found.reports.map(\.pid), reported)
        #expect(found.failures.isEmpty)
    }

    @Test func readsTheStackOfTheThreadThatCrashedAndOfTheExceptionBeforeIt() throws {
        let file = folder.appending(component: "Stack.ips")
        try Data(
            """
            {"bug_type":"309"}
            {"pid":7,"captureTime":"2025-01-01 00:00:01.0000 +0000","exception":{"type":"EXC_CRASH","signal":"SIGABRT","rawCodes":[0,0]},"termination":{"namespace":"SIGNAL","code":6},
            "threads":[{"frames":[{"imageIndex":0,"imageOffset":1}]},{"triggered":true,"frames":[{"imageIndex":1,"imageOffset":504960,"symbol":"abort","symbolLocation":148},{"imageIndex":9,"imageOffset":2}]}],
            "lastExceptionBacktrace":[{"imageIndex":0,"imageOffset":3}],"usedImages":[{"name":"Editor"},{"name":"libsystem_c.dylib"}]}
            """.utf8
        ).write(to: file)
        let report = try #require(try CrashReport(contentsOf: file))
        expectNoDifference(report.faultingThread, [StackFrame(image: "libsystem_c.dylib", imageOffset: 504_960, symbol: "abort", symbolLocation: 148), StackFrame(image: nil, imageOffset: 2)])
        expectNoDifference(report.lastExceptionBacktrace, [StackFrame(image: "Editor", imageOffset: 3)])
        expectNoDifference(report.exception?.signal, "SIGABRT")
    }

    // --- [MATCHING]

    @Test(arguments: [
        (launched: "2026-11-30 16:53:26.2509 -0600", started: "1796079206250899", isWritten: false), (launched: "2026-11-30 16:53:26.2509 -0600", started: "1796079206250900", isWritten: true),
        (launched: "2026-11-30 16:53:26.2509 -0600", started: "1796079206250999", isWritten: true), (launched: "2026-11-30 16:53:26.2509 -0600", started: "1796079206251000", isWritten: false),
        (launched: "2026-11-30 16:53:26.0000 -0600", started: "1796079206000099", isWritten: true), (launched: "2026-11-30 16:53:26.0000 -0600", started: "1796079206000100", isWritten: false),
        (launched: "2026-11-30 16:53:26.250900 -0600", started: "1796079206250900", isWritten: true), (launched: "2026-11-30 16:53:26.250900 -0600", started: "1796079206250901", isWritten: false),
        (launched: "2026-11-30 16:53:26.2509001 -0600", started: "1796079206250900", isWritten: false), (launched: "2026-11-30 16:53:26 -0600", started: "1796079205999999", isWritten: false),
        (launched: "2026-11-30 16:53:26 -0600", started: "1796079206250942", isWritten: true), (launched: "2026-11-30 16:53:26 -0600", started: "1796079207000000", isWritten: false),
        (launched: nil, started: "1796079206250942", isWritten: false)
    ]) func matchesAProcessStartedWithinTheLastDigitOfItsLaunch(launched: String?, started: String, isWritten: Bool) throws {
        let file = folder.appending(component: "Launch.ips")
        try CrashReportFixture.write(to: file, pid: 42, captured: "2026-11-30 16:55:31.5007 -0600", launched: launched)
        let report = try #require(try CrashReport(contentsOf: file))
        expectNoDifference(try ["42", "63"].map { pid in report.isWritten(by: try #require(ProcessInstance(rawValue: "\(pid)@\(started)"))) }, [isWritten, false])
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
        let report = try #require(try CrashReport(contentsOf: file))
        let runningAtCapture = try #require(ProcessInstance(rawValue: "637@1735689601211000"))
        let reusedAfterCapture = try #require(ProcessInstance(rawValue: "637@1735689601271000"))
        expectNoDifference(report.kind, .hang)
        #expect(report.isWritten(by: runningAtCapture, runningAt: report.date))
        #expect(!report.isWritten(by: reusedAfterCapture, runningAt: report.date))
        #expect(!report.isWritten(by: runningAtCapture, runningAt: report.date.addingTimeInterval(-1)))
        #expect(!report.isWritten(by: runningAtCapture))
    }

    // --- [DISCOVERY]

    @Test func answersReportsWrittenSinceADateNewestCrashFirst() throws {
        let cutoff = Date.testEpoch
        try [
            (pid: 101, time: "2025-01-01 00:00:00.0000 +0000", modified: 4.0), (pid: 102, time: "2025-01-01 00:00:01.0000 +0000", modified: 3.0),
            (pid: 103, time: "2025-01-01 00:00:02.0000 +0000", modified: 0.0), (pid: 104, time: "2024-12-31 23:59:59.0000 +0000", modified: 9.0),
            (pid: 105, time: "2024-12-31 23:59:58.0000 +0000", modified: -1.0)
        ].forEach { row in try CrashReportFixture.write(to: folder.appending(component: "\(row.pid).ips"), pid: pid_t(row.pid), captured: row.time, modifiedAt: cutoff.addingTimeInterval(row.modified))
        }
        try CrashReportFixture.write(to: folder.appending(component: "Simulated.ips"), pid: 106, captured: "2025-01-01 00:00:03.0000 +0000", isSimulated: true, modifiedAt: cutoff)
        expectNoDifference([2, .max].map { limit in CrashReport.reports(since: cutoff, limit: limit, in: [folder]).reports.map(\.pid) }, [[103, 102], [103, 102, 101, 104]])
        expectNoDifference(CrashReport.reports(since: cutoff, before: cutoff.addingTimeInterval(3), in: [folder]).reports.map(\.pid), [103])
    }

    @Test func namesEachReportItCannotRead() throws {
        try [
            ("Header.ips", #"{"bug_type":309}"#), ("Body.ips", "{\"bug_type\":\"309\"}\n{"), ("NoBody.ips", #"{"bug_type":"309"}"#),
            ("Time.ips", "{\"bug_type\":\"309\"}\n{\"pid\":106,\"captureTime\":\"2025-01-01 00:00:03.0000 +0000 invalid\"}"), ("Field.hang", "Date/Time: 2025-01-01 00:00:01.241 +0000\n"),
            ("Stackshot.ips", "{\"bug_type\":\"288\"}\n{\"snapshot\":[]}"), ("Reset.diag", "{\"bug_type\":\"115\"}\n{}"), ("Notes.txt", "none")
        ].forEach { name, contents in try Data(contents.utf8).write(to: folder.appending(component: name)) }
        let found = CrashReport.reports(in: [folder, folder.appending(component: "absent")])
        let refused = try found.failures.map { failure in try #require(failure[case: \.decoding]?.1?.lastComponent?.string) }
        expectNoDifference(refused.sorted(), ["Body.ips", "Field.hang", "Header.ips", "NoBody.ips", "Time.ips"])
        #expect(found.reports.isEmpty)
    }

    // --- [WATCHING]

    @Test func anUnfinishedReportFailsAndArrivesOnceItIsWhole() async throws {
        let file = folder.appending(component: "Worker.ips")
        try Data("{\"bug_type\":\"309\"}\n{".utf8).write(to: file)
        var reads = CrashReport.written(since: .distantPast, in: [folder]).makeAsyncIterator()
        let unfinished = try await reads.requireNext()
        expectNoDifference(unfinished.failure?[case: \.decoding]?.1?.lastComponent?.string, "Worker.ips")
        try CrashReportFixture.write(to: file, pid: 42, captured: spellings[0].captured)
        let whole = try await reads.requireNext().get().pid
        try CrashReportFixture.write(to: folder.appending(component: "Other.ips"), pid: 43, captured: spellings[0].captured)
        let next = try await reads.requireNext().get().pid
        expectNoDifference([whole, next], [42, 43])
    }

    @Test func awaitsAReportNoLongerThanAsked() async throws {
        let process = try #require(ProcessInstance(rawValue: "42@123456"))
        let error = await #expect(throws: ProcessError.self) { try await process.crashReport(within: .seconds(5), in: [folder], clock: HeldClock()) }
        expectNoDifference(error?[case: \.timedOut], .seconds(5))
    }

    @Test func findsTheExactGenerationWhileTheDeadlineIsHeld() async throws {
        let process = try #require(ProcessInstance(rawValue: "42@1796079206250942"))
        let file = folder.appending(component: "Worker.ips")
        let clock = HeldClock { _ in
            try CrashReportFixture.write(to: file, pid: process.pid, captured: spellings[0].captured, launched: spellings[0].launched, modifiedAt: spellings[0].capture)
            try await Task.waitForCancellation()
        }
        let report = try await process.crashReport(within: .seconds(5), in: [folder], clock: clock)
        expectNoDifference(report.pid, process.pid)
        let launch = try #require(report.launched)
        #expect(abs(launch.timeIntervalSince(spellings[0].launch)) < 0.000_001)
    }
}
