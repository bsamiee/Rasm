internal import Concurrency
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
        let (whole, fraction) = max(.seconds(1), duration).components
        let pause = max(.milliseconds(1), interval).components
        let unit = Duration.milliseconds(1).components.attoseconds
        let seconds = try ProcessError.require(Int32(exactly: Int128(whole) + (fraction > 0 ? 1 : 0)), or: .system(.overflow))
        let milliseconds = try ProcessError.require(Int32(exactly: Int128(pause.seconds) * 1_000 + Int128(pause.attoseconds / unit)), or: .system(.overflow))
        let (folder, name) = (directory ?? samplesDirectory, UUID().uuidString)
        let (partial, report) = (folder.appending(component: name), folder.appending(component: "\(name).sample.txt"))
        let arguments = [String(pid), String(seconds), String(milliseconds), "-mayDie", "-file", partial.path(percentEncoded: false)]
        try ProcessError.catching {
            try requireLive()
            try folder.createDirectory()
            try requireLive()
        }
        do throws(ProcessError) {
            try await Configuration(executable: .path("/usr/bin/sample"), arguments: Arguments(arguments)).output(.discarded)
            try ProcessError.require(ProcessError.catching(presence) != .replaced, .system(.noSuchProcess))
            try ProcessError.checkCancellation()
            try ProcessError.catching { try partial.localPath.rename(to: report.localPath) }
            return report
        } catch {
            _ = Result(catching: partial.remove)
            throw error
        }
    }

    public func samples(since earliest: Date = .distantPast, in directory: URL? = nil) throws(FileError) -> [URL] {
        let entries = (directory ?? samplesDirectory).entries { file in file.lastPathComponent.hasSuffix(".sample.txt") }
        let written = try entries.map { file, status throws(FileError) in (file: file, stat: try status.get()) }
        return written.compactMap { file, stat in stat.flatMap { stat in stat.type == .regular && stat.modificationDate >= earliest ? (file: file, at: stat.modified) : nil } }.sorted {
            first, second in (first.at, first.file.lastPathComponent) > (second.at, second.file.lastPathComponent)
        }.map(\.file)
    }
}
