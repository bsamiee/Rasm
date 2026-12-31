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
        let written = try NamedPipe("written")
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
        let line = try await written.line(within: .seconds(10))
        expectNoDifference(line, "ran")
    }

    @Test func runsNothingOnceCancelled() async throws {
        let command = try ExitCommand("/usr/bin/touch", arguments: [path])
        let process = command.process
        try command.cancel()
        _ = try await process.waitForExit()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func cancellationAfterTheReaderExitsReportsTheBrokenPipe() async {
        await #expect(processExitsWith: .success) { [path = path as String] in
            let command = try ExitCommand("/usr/bin/touch", arguments: [path])
            let process = command.process
            try process.signal(SIGKILL)
            _ = try await process.waitForExit()
            do throws(Errno) {
                try command.cancel()
                Issue.record("Cancellation wrote to a departed command")
            } catch { #expect(error == .brokenPipe) }
            #expect(!FileManager.default.fileExists(atPath: path))
        }
    }
}
