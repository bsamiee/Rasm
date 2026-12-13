internal import Encoding
internal import Files
package import Foundation
package import Processes
internal import Subprocess
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum ProcessSampler: Sendable {
    package static func directory(for process: ProcessInstance) -> URL { URL.temporaryDirectory.appending(components: "sample", process.rawValue, directoryHint: .isDirectory) }

    package static func samples(of process: ProcessInstance, since earliest: Date = .distantPast, in directory: URL? = nil) throws(DiagnosticError) -> [URL] {
        let reports = directory ?? self.directory(for: process)
        let written: [(report: URL, at: Date)] = try DiagnosticError.catching(subject: reports.path(percentEncoded: false)) {
            try reports.ifPresent {
                try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey]).compactMap { report in
                    try report.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate.map { at in (report, at) }
                }
            } ?? []
        }
        return written.filter { sample in sample.at >= earliest }.sorted(using: KeyPathComparator(\.at, order: .reverse)).map(\.report)
    }

    package static func sample(_ process: ProcessInstance, for duration: Duration, in directory: URL? = nil) async throws(DiagnosticError) -> URL {
        let absence = DiagnosticError(subject: process.rawValue, reason: .system(.noSuchProcess))
        _ = try (process.hasExited ? absence : nil).map { failure throws(DiagnosticError) in throw failure }
        let reports = directory ?? self.directory(for: process)
        let report = reports.appending(component: "\(Date.now.formatted(.iso8601)).sample.txt")
        try DiagnosticError.catching(subject: reports.path(percentEncoded: false)) { try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true) }
        try await DiagnosticError.catching(subject: process.rawValue, as: { (error: ProcessError) in process.hasExited ? .system(.noSuchProcess) : .process(error) }) {
            () async throws(ProcessError) -> Void in
            try await Configuration(
                executable: .name("sample"), arguments: [String(process.pid), String(Int((duration / .seconds(1)).rounded(.up))), "-mayDie", "-file", report.path(percentEncoded: false)]
            ).run(input: .none, output: .discarded, error: .string(limit: Configuration.outputByteLimit)) { _ in }
        }
        switch try? ProcessInstance(of: process.pid) {
        case let current? where current != process:
            try DiagnosticError.catching(subject: report.path(percentEncoded: false)) { try FileManager.default.removeItem(at: report) }
            throw absence
        case .some, nil: return report
        }
    }
}
