internal import Encoding
internal import Files
internal import Foundation
internal import Logging
internal import Processes

// --- [TYPES] ---------------------------------------------------------------------------

struct CrashReportMonitor: Sendable {
    static let sinceKey = "crashReports.since"

    var directories = CrashReport.directories
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)

    func scan(since earliest: Date?, now: Date, bundle: Bundle = .main) -> (reports: [(report: CrashReport, json: Result<String, HostingError>)], failures: [FileError], scannedAt: Date) {
        let found: (reports: [CrashReport], failures: [FileError]) =
            switch earliest {
            case let start? where start < now: CrashReport.reports(since: start, before: now, in: directories) { report in report.kind == .crash && report.isWritten(by: bundle) }
            default: ([], [])
            }
        let encoded = found.reports.map { report in
            (report: report, json: Result { () throws(HostingError) in try HostingError.catching(at: report.url) { String(decoding: try encoder.encode(report), as: UTF8.self) } })
        }
        return (encoded, found.failures, now)
    }

    func log(to logger: Logger, now: Date, bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        let scan = scan(since: defaults.object(forKey: Self.sinceKey) as? Date, now: now, bundle: bundle)
        scan.failures.forEach { logger.warning("Crash report read failed", error: $0) }
        scan.reports.forEach { entry in
            switch entry.json {
            case .success(let json): logger.critical("Previous crash report", metadata: ["file": "\(entry.report.url.lastPathComponent, privacy: .public)", "report": "\(json, privacy: .private)"])
            case .failure(let error): logger.warning("Crash report encode failed", error: error)
            }
        }
        defaults.set(scan.scannedAt, forKey: Self.sinceKey)
    }
}
