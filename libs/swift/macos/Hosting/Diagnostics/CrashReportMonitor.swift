internal import Encoding
internal import Files
internal import Foundation
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

struct CrashReportMonitor: Sendable {
    static let sinceKey = "crashReports.since"

    var directories = CrashReport.directories
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)

    func scan(since earliest: Date?, now: Date = .now, bundle: Bundle = .main) -> (reports: [(report: CrashReport, json: Result<String, HostingError>)], failures: [FileError], scannedAt: Date) {
        let found = CrashReport.reports(since: earliest ?? now, in: directories) { report in report.kind == .crash && report.isWritten(by: bundle) }
        let encoded = found.reports.map { report in
            (report: report, json: Result { () throws(HostingError) in try HostingError.catching(at: report.url) { String(decoding: try encoder.encode(report), as: UTF8.self) } })
        }
        return (encoded, found.failures, now)
    }
}
