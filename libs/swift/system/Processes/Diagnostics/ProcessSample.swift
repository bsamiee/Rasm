internal import Concurrency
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
        try ProcessError.checkCancellation()
        try ProcessError.catching(requireLive)
        let folder = directory ?? samplesDirectory
        let name = UUID().uuidString
        let partial = folder.appending(component: name)
        let report = folder.appending(component: "\(name).sample.txt")
        try ProcessError.catching { try folder.createDirectory() }
        let arguments = [String(pid), "\(max(1, Int((duration / .seconds(1)).rounded(.up))))", "\(max(1, Int(interval / .milliseconds(1))))", "-mayDie", "-file", partial.path(percentEncoded: false)]
        do throws(ProcessError) {
            try await Configuration(executable: .path("/usr/bin/sample"), arguments: Arguments(arguments)).output(.discarded)
            switch try ProcessError.catching(presence) {
            case .replaced: throw .system(.noSuchProcess)
            case .living, .gone, .zombie:
                try ProcessError.catching { try partial.localPath.rename(to: report.localPath) }
                return report
            }
        } catch {
            _ = Result(catching: partial.remove)
            throw error
        }
    }

    public func samples(since earliest: Date = .distantPast, in directory: URL? = nil) throws(FileError) -> [URL] {
        let (folder, keys) = (directory ?? samplesDirectory, Set<URLResourceKey>([.contentModificationDateKey, .isRegularFileKey]))
        let written = try FileError.ifPresent(folder) {
            try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys)).lazy.filter { file in file.lastPathComponent.hasSuffix(".sample.txt") }.compactMap {
                file in
                let values = try file.resourceValues(forKeys: keys)
                return values.isRegularFile == true ? values.contentModificationDate.map { date in (file: file, at: date) } : nil
            }
        }
        return (written ?? []).filter { sample in sample.at >= earliest }.sorted { first, second in (first.at, first.file.lastPathComponent) > (second.at, second.file.lastPathComponent) }.map(\.file)
    }
}
