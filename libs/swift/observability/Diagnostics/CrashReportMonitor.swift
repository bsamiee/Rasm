internal import Encoding
internal import Errors
package import Foundation

// --- [SERVICES] ------------------------------------------------------------------------

package struct CrashReportMonitor: Sendable {
    package struct Scan: Sendable {
        package let reports: [(report: CrashReport, json: Result<String, DiagnosticError>)]
        package let failures: [DiagnosticError]
        package let scannedAt: Date
    }

    package static let sinceKey = "crashReports.since"
    private let directories: [URL]
    private let encoder = JSONLines.encoder()

    package init(directories: [URL] = CrashReport.directories) {
        self.directories = directories
    }

    package func scan(since earliest: Date?, now: Date = .now, bundle: Bundle = .main) -> Scan {
        let found = CrashReport.reports(since: earliest ?? now, in: directories) { report in
            report.kind == .crash && report.isWritten(by: bundle)
        }
        let encoded = found.reports.map { report in
            let json: Result<String, DiagnosticError>
            do {
                json = .success(String(decoding: try encoder.encode(report), as: UTF8.self))
            } catch {
                json = .failure(DiagnosticError(subject: report.url.path(percentEncoded: false), error))
            }
            return (report: report, json: json)
        }
        return Scan(reports: encoded, failures: found.failures, scannedAt: now)
    }
}
