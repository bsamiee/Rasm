internal import Encoding
internal import Foundation

// --- [SERVICES] ------------------------------------------------------------------------

struct CrashReportMonitor: Sendable {
    struct Configuration: Equatable, Sendable {
        static let defaultSinceKey = "crashReports.since"

        var directories: [URL]
        var sinceKey: String

        init(directories: [URL] = CrashReport.directories, sinceKey: String = Self.defaultSinceKey) {
            self.directories = directories
            self.sinceKey = sinceKey
        }
    }

    struct Scan: Sendable {
        let reports: [(report: CrashReport, json: Result<String, HostingError>)]
        let failures: [HostingError]
        let scannedAt: Date
    }

    static let sinceKey = Configuration.defaultSinceKey

    private let directories: [URL]
    private let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)

    init(configuration: Configuration = .init()) { directories = configuration.directories }

    init(directories: [URL]) { self.init(configuration: Configuration(directories: directories)) }

    func scan(since earliest: Date?, now: Date = .now, bundle: Bundle = .main) -> Scan {
        let found = CrashReport.reports(since: earliest ?? now, in: directories) { report in report.kind == .crash && report.isWritten(by: bundle) }
        let encoded = found.reports.map { report in
            (
                report: report,
                json: Result { () throws(HostingError) in
                    try HostingError.catching(at: report.url) {
                        let data = try encoder.encode(report)
                        return switch String(validating: data, as: UTF8.self) {
                        case let text?: text
                        case nil: throw EncodingError.invalidValue(report, .init(codingPath: [], debugDescription: "Encoded crash report is not valid UTF-8"))
                        }
                    }
                }
            )
        }
        return Scan(reports: encoded, failures: found.failures, scannedAt: now)
    }
}
