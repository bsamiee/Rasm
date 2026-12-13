internal import Encoding
package import Foundation

// --- [SERVICES] ------------------------------------------------------------------------

package struct CrashReportMonitor: Sendable {
    package struct Scan: Sendable {
        package let reports: [(report: CrashReport, json: Result<String, HostingError>)]
        package let failures: [HostingError]
        package let scannedAt: Date
    }

    package static let sinceKey = "crashReports.since"
    private let directories: [URL]
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)

    package init(directories: [URL] = CrashReport.directories) { self.directories = directories }

    package func scan(since earliest: Date?, now: Date = .now, bundle: Bundle = .main) -> Scan {
        let found = CrashReport.reports(since: earliest ?? now, in: directories) { report in report.kind == .crash && report.isWritten(by: bundle) }
        let encoded = found.reports.map { report in
            (report: report, json: Result { () throws(HostingError) in try HostingError.catching(at: report.url) { String(decoding: try encoder.encode(report), as: UTF8.self) } })
        }
        return Scan(reports: encoded, failures: found.failures, scannedAt: now)
    }
}
