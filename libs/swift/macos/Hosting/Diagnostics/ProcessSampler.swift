internal import Encoding
internal import Files
package import Foundation
package import Processes
internal import Subprocess
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum ProcessSampler: Sendable {
    package struct Configuration: Equatable, Sendable {
        package static let defaultDirectoryName = "sample"
        package static let defaultFileExtension = "sample.txt"
        package static let defaultExecutableName = "sample"

        package var directoryName: String
        package var fileExtension: String
        package var executableName: String
        package var errorByteLimit: Int

        package init(
            directoryName: String = Self.defaultDirectoryName,
            fileExtension: String = Self.defaultFileExtension,
            executableName: String = Self.defaultExecutableName,
            errorByteLimit: Int = Subprocess.Configuration.outputByteLimit
        ) {
            self.directoryName = directoryName
            self.fileExtension = fileExtension
            self.executableName = executableName
            self.errorByteLimit = max(0, errorByteLimit)
        }
    }

    package static func directory(for process: ProcessInstance, configuration: Configuration = .init()) -> URL {
        URL.temporaryDirectory.appending(components: configuration.directoryName, process.rawValue, directoryHint: .isDirectory)
    }

    package static func samples(of process: ProcessInstance, since earliest: Date = .distantPast, in directory: URL? = nil, configuration: Configuration = .init()) throws(HostingError) -> [URL] {
        let reports = directory ?? self.directory(for: process, configuration: configuration)
        let written: [(report: URL, at: Date)] = try HostingError.catching(at: reports) {
            try reports.ifPresent {
                try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey]).compactMap { report in
                    try report.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate.map { at in (report, at) }
                }
            } ?? []
        }
        return written.filter { sample in sample.at >= earliest }.sorted(using: KeyPathComparator(\.at, order: .reverse)).map(\.report)
    }

    package static func sample(_ process: ProcessInstance, for duration: Duration, in directory: URL? = nil, configuration: Configuration = .init()) async throws(HostingError) -> URL {
        let absence = HostingError(.system(.noSuchProcess))
        switch Result(catching: { () throws(Errno) in try process.presence() }) {
        case .success(.living):
            let reports = directory ?? self.directory(for: process, configuration: configuration)
            let report = reports.appending(component: "\(Date.now.formatted(.iso8601)).\(configuration.fileExtension)")
            try HostingError.catching(at: reports) { try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true) }
            try await HostingError.catching(
                as: { (error: ProcessError) in process.hasExited ? .system(.noSuchProcess) : .process(error) },
                { () async throws(ProcessError) in
                    try await Subprocess.Configuration(
                        executable: .name(configuration.executableName),
                        arguments: [String(process.pid), String(max(1, Int((duration / .seconds(1)).rounded(.up)))), "-mayDie", "-file", report.path(percentEncoded: false)]
                    ).run(input: .none, output: .discarded, error: .string(limit: configuration.errorByteLimit)) { _ in }
                })
            return switch Result(catching: { () throws(Errno) in try ProcessInstance(of: process.pid) }) {
            case .success(let current) where current != process:
                try HostingError.catching(at: report) { try FileManager.default.removeItem(at: report) }
                throw absence
            case .success, .failure(.noSuchProcess): report
            case .failure(let code): throw HostingError(.system(code))
            }
        case .success(.zombie), .success(.gone), .success(.replaced), .failure(.noSuchProcess): throw absence
        case .failure(let code): throw HostingError(.system(code))
        }
    }
}
