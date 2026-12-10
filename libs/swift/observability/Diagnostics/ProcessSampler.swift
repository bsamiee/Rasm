import Files
package import Foundation
package import Processes
import Subprocess
import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum ProcessSampler: Sendable {
    package static func directory(for process: ProcessInstance) -> URL {
        URL.temporaryDirectory.appending(components: "sample", process.rawValue, directoryHint: .isDirectory)
    }

    package static func samples(
        of process: ProcessInstance,
        since earliest: Date = .distantPast,
        in directory: URL? = nil,
    ) throws(DiagnosticError) -> [URL] {
        let reports = directory ?? self.directory(for: process)
        let subject = reports.path(percentEncoded: false)
        let written: [(report: URL, at: Date)] = try Result(catching: {
            try reports.ifPresent {
                try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey]).compactMap { report in
                    try report.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate.map { at in (report, at) }
                }
            } ?? []
        })
        .mapError { error in DiagnosticError(subject: subject, error) }
        .get()
        return written.filter { sample in sample.at >= earliest }.sorted(using: KeyPathComparator(\.at, order: .reverse)).map(\.report)
    }

    package static func sample(
        _ process: ProcessInstance,
        for duration: Duration,
        in directory: URL? = nil,
    ) async throws(DiagnosticError) -> URL {
        guard !process.hasExited else { throw DiagnosticError(subject: process.rawValue, reason: .system(.noSuchProcess)) }
        let reports = directory ?? self.directory(for: process)
        let report = reports.appending(component: "\(Date.now.formatted(.iso8601)).sample.txt")
        do {
            try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        } catch {
            throw DiagnosticError(subject: reports.path(percentEncoded: false), error)
        }
        do throws(ProcessError) {
            try await Configuration(
                executable: .name("sample"),
                arguments: [String(process.pid), String(Int((duration / .seconds(1)).rounded(.up))), "-mayDie", "-file", report.path(percentEncoded: false)],
            )
            .run(input: .none, output: .discarded, error: .string(limit: 1 << 20)) { _ in }
        } catch  where process.hasExited {
            throw DiagnosticError(subject: process.rawValue, reason: .system(.noSuchProcess))
        } catch {
            throw DiagnosticError(subject: process.rawValue, reason: .process(error))
        }
        switch Result(catching: { () throws(Errno) -> ProcessInstance in try ProcessInstance(of: process.pid) }) {
            case .success(let holder) where holder != process:
                do {
                    try FileManager.default.removeItem(at: report)
                } catch {
                    throw DiagnosticError(subject: report.path(percentEncoded: false), error)
                }
                throw DiagnosticError(subject: process.rawValue, reason: .system(.noSuchProcess))
            case .success, .failure:
                return report
        }
    }
}
