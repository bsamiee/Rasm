internal import Concurrency
internal import Encoding
public import Files
public import Foundation
internal import Subprocess
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    private static let sampleSuffix = ".sample.txt"

    public var samplesDirectory: URL { URL.temporaryDirectory.appending(components: "sample", rawValue, directoryHint: .isDirectory) }

    public func sample(
        for duration: Duration = .seconds(1), every interval: Duration = .milliseconds(1), in directory: URL? = nil, fullPaths: Bool = false, within timeout: Duration? = nil,
        clock: some Clock<Duration> = SuspendingClock()
    ) async throws(ProcessError) -> URL {
        try ProcessError.checkCancellation()
        let (whole, remainder) = duration.attoseconds.quotientAndRemainder(dividingBy: Duration.seconds(1).attoseconds)
        let seconds = try ProcessError.require(Int32(exactly: max(1, whole + (remainder > 0 ? 1 : 0))), or: .system(.overflow))
        let milliseconds = try ProcessError.require(Int32(exactly: max(1, interval.attoseconds / Duration.milliseconds(1).attoseconds)), or: .system(.overflow))
        let folder = directory ?? samplesDirectory
        let options = [String(pid), String(seconds), String(milliseconds), "-mayDie"] + (fullPaths ? ["-fullPaths"] : [])
        _ = try ProcessError.catching(requireLive)
        return try await folder.withTemporaryDirectory { stage async throws(ProcessError) -> URL in
            try await ProcessError.catching {
                let name = stage.lastPathComponent
                let report = folder.appending(component: name + Self.sampleSuffix, directoryHint: .notDirectory)
                let destination = try report.localPath
                let partial = try stage.appending(component: name, directoryHint: .notDirectory).localPath
                let arguments = Arguments(options + ["-file", partial.string])
                let command = Configuration(executable: .path("/usr/bin/sample"), arguments: arguments, platformOptions: .session(shutDownWithin: .zero))
                try requireLive()
                try await command.output(.discarded, within: timeout, clock: clock)
                let written = try FileError.catching(at: partial) { try partial.stat(followTargetSymlink: false) }
                try FileError.require(written.type == .regular && written.size > 0, .system(.ioError, at: partial))
                try Errno.require(presence() != .replaced, .noSuchProcess)
                try ProcessError.checkCancellation()
                try FileError.catching(at: destination) { try partial.rename(to: destination, options: .exclusive) }
                return report
            }
        }
    }

    public func samples(since earliest: Date = .distantPast, in directory: URL? = nil) throws(FileError) -> [URL] {
        let entries = (directory ?? samplesDirectory).entries { file in file.lastPathComponent.hasSuffix(Self.sampleSuffix) }
        let written = try entries.mapCollectingErrors { file, status throws(FileError) in (file: file, stat: try status.get()) }
        return written.compactMap { file, stat in stat.flatMap { stat in stat.type == .regular && stat.modificationDate >= earliest ? (file: file, at: stat.modified) : nil } }.sorted {
            first, second in (first.at, first.file.lastPathComponent) > (second.at, second.file.lastPathComponent)
        }.map(\.file)
    }
}
