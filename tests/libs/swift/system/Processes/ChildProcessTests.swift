internal import CasePathsCore
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Processes
internal import Subprocess
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func shell(_ script: String, inheriting descriptors: [FileDescriptor] = []) -> Configuration {
    Configuration(
        executable: .path("/bin/sh"), arguments: Arguments(["-c", script] + descriptors.map { descriptor in String(descriptor.rawValue) }),
        platformOptions: .session(shutDownWithin: .zero).spawning(inheriting: descriptors))
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ChildProcessTests {
    @Test(arguments: [(#"printf 'first\nlast\n' >&2; exit 3"#, TerminationStatus.exited(3), "first\nlast\n"), ("kill -TERM $$", .signaled(SIGTERM), "")])
    func failsWithTheStatusAndWholeStandardErrorOfItsChild(script: String, status: TerminationStatus, standardError: String) async throws {
        let failure = try await #require(throws: ProcessError.self) { try await shell(script).output() }
        let exit = try #require(failure[case: \.exit])
        #expect(exit.0 == .path("/bin/sh"))
        #expect(exit.1 == status)
        #expect(exit.standardError == standardError)
    }

    @Test func returnsTheOutputOfAnAcceptedStatus() async throws {
        let output = try await shell("cat; exit 3").output(.data(limit: 16), input: .string("text")) { status in status == .exited(3) }
        #expect(output == Data("text".utf8))
    }

    @Test func splitsLinesAtTheirSeparatorAlone() async throws {
        let lines = try await shell(#"printf '{"text":"a\342\200\250b"}\n2\n'"#).lines { lines async throws(ProcessError) in
            try await ProcessError.catching { try await lines.reduce(into: [String]()) { lines, line in lines.append(line) } }
        }
        #expect(lines == ["{\"text\":\"a\u{2028}b\"}", "2"])
    }

    @Test(arguments: ["exec yes", "echo y; sleep 5; echo finished >&$0", "trap '' PIPE; while echo y; do :; done; exit 1"]) func endsAChildWhoseReaderHasTheLinesItWanted(script: String) async throws {
        let (readEnd, writeEnd) = try FileDescriptor.pipe()
        let reader = OwnedFileDescriptor(readEnd)
        let writer = OwnedFileDescriptor(writeEnd)
        let first = try await shell(script, inheriting: [writeEnd]).lines { lines async throws(ProcessError) in try await ProcessError.catching { try await lines.first { _ in true } } }
        try writer.close()
        let written = try await reader.descriptor.chunks().reduce(into: Data()) { written, chunk in written.append(chunk) }
        #expect(first == "y")
        #expect(String(decoding: written, as: UTF8.self) == "")
    }

    @Test func failsWithTheSignalOfAChildThatWroteItsLastLine() async throws {
        let failure = try await #require(throws: ProcessError.self) {
            try await shell("echo y; kill -PIPE $$").lines { lines async throws(ProcessError) in try await ProcessError.catching { try await lines.reduce(0) { count, _ in count + 1 } } }
        }
        #expect(failure[case: \.exit]?.1 == .signaled(SIGPIPE))
    }

    @Test func keepsTheStandardErrorOfAChildFailingUnderItsReader() async throws {
        let failure = try await #require(throws: ProcessError.self) {
            try await shell("echo why >&2; exit 3").lines { lines async throws(ProcessError) in try await ProcessError.catching { try await lines.reduce(0) { count, _ in count + 1 } } }
        }
        #expect(failure[case: \.exit]?.standardError == "why\n")
    }

    @Test func refusesALineOverItsLimit() async throws {
        let read: @Sendable (Int) async throws(ProcessError) -> Int = { limit async throws(ProcessError) in
            try await shell("printf 12345").lines(maxLineBytes: limit) { lines async throws(ProcessError) in
                try await ProcessError.catching { try await lines.reduce(0) { count, line in count + line.utf8.count } }
            }
        }
        #expect(try await read(5) == 5)
        let failure = try await #require(throws: ProcessError.self) { try await read(4) }
        #expect(failure[case: \.subprocess]?.code == .outputLimitExceeded)
    }

    // --- [ENDINGS]

    @Test func reportsCancellationInPlaceOfTheSignalThatEndedItsChild() async throws {
        let (started, start) = AsyncStream<Void>.makeStream()
        let child = Task {
            await Result { () async throws(ProcessError) in
                try await shell("echo ready; exec sleep 60").lines { lines async throws(ProcessError) in try await ProcessError.catching { try await lines.reduce(into: ()) { _, _ in start.yield() } }
                }
            }
        }
        _ = await started.first { _ in true }
        child.cancel()
        let failure = try await #require(throws: ProcessError.self) { try await child.value.get() }
        #expect(failure.is(\.cancelled))
    }

    @Test func endsItsChildAtTheTimeLimit() async throws {
        let (readEnd, writeEnd) = try FileDescriptor.pipe()
        defer { _ = Result { try [readEnd, writeEnd].forEach { end in try end.close() } } }
        let pid = Mutex<pid_t?>(nil)
        let clock = HeldClock { _ in
            var line = [UInt8](repeating: 0, count: 16)
            let count = try line.withUnsafeMutableBytes { buffer in try unsafe readEnd.read(into: buffer) }
            let stated = pid_t(String(decoding: line.prefix(max(0, count - 1)), as: UTF8.self))
            pid.withLock { held in held = stated }
        }
        let failure = try await #require(throws: ProcessError.self) { try await shell("echo $$ >&$0; exec sleep 60", inheriting: [writeEnd]).output(within: .seconds(1), clock: clock) }
        #expect(failure[case: \.timedOut] == .seconds(1))
        let ended = try #require(pid.withLock { held in held })
        #expect(kill(ended, 0) == -1)
    }

    @Test func startsNoChildWithoutTime() async throws {
        let failure = try await #require(throws: ProcessError.self) { try await shell("exit 0").output(within: .zero) }
        #expect(failure[case: \.timedOut] == .zero)
    }
}
