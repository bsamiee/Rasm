internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Files
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ExitCommandTests {
    private let path: String

    init() throws { path = try TemporaryFolder.current.url.appending(component: "written").path(percentEncoded: false) }

    @Test func runsItsCommandWhenItsWholeProcessGroupIsKilled() async throws {
        _ = try fileCall { unsafe FilePath(path).withPlatformString { path in unsafe mkfifo(path, S_IRUSR | S_IWUSR) } }
        let reading = OwnedFileDescriptor(try FileDescriptor.open(FilePath(path), .readWrite))
        await #expect(processExitsWith: .signal(SIGKILL)) { [path = path as String] in
            switch getpgrp() {
            case getpid(): break
            default: _ = try fileCall { setpgid(0, 0) }
            }
            let command = try ExitCommand("/bin/sh", arguments: ["-c", #"echo ran > "$0""#, path])
            kill(0, SIGKILL)
            pause()
            try command.cancel()
        }
        let chunks = reading.descriptor.chunks()
        let written = try await Task.withDeadline(in: .seconds(10)) {
            var message = Data()
            _ = try await chunks.first { chunk in
                message.append(chunk)
                return message.contains(UInt8(ascii: "\n"))
            }
            return message
        }
        expectNoDifference(try #require(written), Data("ran\n".utf8))
    }

    @Test func runsNothingOnceCancelled() async throws {
        let command = try ExitCommand("/usr/bin/touch", arguments: [path])
        let process = command.process
        try command.cancel()
        _ = try await process.waitForExit()
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}
