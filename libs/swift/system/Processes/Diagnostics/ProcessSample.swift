internal import Darwin
internal import Encoding
public import Files
public import Foundation
internal import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    public var samplesDirectory: URL { URL.temporaryDirectory.appending(components: "sample", rawValue, directoryHint: .isDirectory) }

    public func sample(for duration: Duration = .seconds(1), every interval: Duration = .milliseconds(1), in directory: URL? = nil) async throws(ProcessError) -> URL {
        let absent = ProcessError.system(.noSuchProcess)
        try requireLiving(or: absent)
        let folder = directory ?? samplesDirectory
        let report = folder.appending(component: "\(Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeSeparator(.omitted))).sample.txt")
        try ProcessError.catching { try FileError.catching(at: folder.filePath) { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } }
        let arguments = [String(pid), "\(max(1, Int((duration / .seconds(1)).rounded(.up))))", "\(max(1, Int(interval / .milliseconds(1))))", "-mayDie", "-file", report.path(percentEncoded: false)]
        do throws(ProcessError) { try await Configuration(executable: .path("/usr/bin/sample"), arguments: Arguments(arguments)).output(.discarded) } catch { throw hasExited ? absent : error }
        switch Result(catching: presence) {
        case .success(.replaced):
            _ = Result { try FileManager.default.removeItem(at: report) }
            throw absent
        case .success, .failure: return report
        }
    }

    private func requireLiving(or absent: ProcessError) throws(ProcessError) {
        switch Result(catching: presence) {
        case .success(.living): ()
        case .success(.zombie), .success(.gone), .success(.replaced): throw absent
        case .failure(let code): throw .system(code)
        }
    }

    public func samples(since earliest: Date = .distantPast, in directory: URL? = nil) throws(FileError) -> [URL] {
        let (folder, keys) = (directory ?? samplesDirectory, Set<URLResourceKey>([.contentModificationDateKey, .isRegularFileKey]))
        let written = try FileError.ifPresent(folder) {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).filter { file in file.lastPathComponent.hasSuffix(".sample.txt") }.compactMap { file in
                let values = try file.resourceValues(forKeys: keys)
                return values.isRegularFile == true ? values.contentModificationDate.map { date in (file: file, at: date) } : nil
            }
        }
        return (written ?? []).filter { sample in sample.at >= earliest }.sorted { first, second in (first.at, first.file.lastPathComponent) > (second.at, second.file.lastPathComponent) }.map(\.file)
    }
}
