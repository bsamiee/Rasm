internal import Encoding
internal import Files
package import Foundation
package import Processes
internal import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            directoryName: String = Self.defaultDirectoryName, fileExtension: String = Self.defaultFileExtension, executableName: String = Self.defaultExecutableName,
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
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let suffix = "." + configuration.fileExtension
        let written: [(report: URL, at: Date)] = try HostingError.catching(at: reports) {
            try reports.ifPresent {
                try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: Array(keys)).filter { $0.lastPathComponent.hasSuffix(suffix) }.compactMap { report in
                    let values = try report.resourceValues(forKeys: keys)
                    return values.isRegularFile == true ? values.contentModificationDate.map { at in (report, at) } : nil
                }
            } ?? []
        }
        return written.filter { sample in sample.at >= earliest }.sorted { first, second in (first.at, first.report.lastPathComponent) > (second.at, second.report.lastPathComponent) }.map(\.report)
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
                { () async throws(ProcessError) -> Void in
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
