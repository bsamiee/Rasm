import CustomDump
import Foundation
import Testing

@testable import Diagnostics

// --- [CONSTANTS] -----------------------------------------------------------------------

private let spellings: [(label: String, captured: String, launched: String, capture: Date, launch: Date)] = [
    (
        label: "the system reporter's four fraction digits", captured: "2026-11-30 16:55:31.5000 -0600", launched: "2026-11-30 16:53:26.2500 -0600",
        capture: Date(timeIntervalSince1970: 1_796_079_331.5), launch: Date(timeIntervalSince1970: 1_796_079_206.25),
    ),
    (
        label: "Adobe's reporter's whole seconds", captured: "2026-11-29 19:27:34 -0600", launched: "2026-11-28 21:53:37 -0600",
        capture: Date(timeIntervalSince1970: 1_796_002_054), launch: Date(timeIntervalSince1970: 1_795_924_417),
    ),
]

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1)))
final class DiagnosticReportTests {
    let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString).resolvingSymlinksInPath()

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    deinit {
        do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) }
    }

    @Test(arguments: spellings)
    func readsTheCaptureAndLaunchInstantsInEachSpellingCrashReportersWrite(label: String, captured: String, launched: String, capture: Date, launch: Date) throws {
        let file = folder.appending(component: "Probe-2026-11-30.ips")
        let body = #"{"pid":9817,"captureTime":"\#(captured)","procLaunch":"\#(launched)","procPath":"/Applications/Probe.app/Contents/MacOS/Probe"}"#
        let written: String = #"{"bug_type":"309"}"# + "\n" + body
        try Data(written.utf8).write(to: file)
        let unread: Comment = "\(label) reads as no crash report"
        let report: DiagnosticReport = try #require(try DiagnosticReport(file), unread)
        expectNoDifference(report.date, capture, label)
        expectNoDifference(report.launched, launch, label)
    }
}
