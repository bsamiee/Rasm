internal import CasePathsCore
internal import Concurrency
internal import CustomDump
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

private func shell(_ script: String, inheriting descriptors: [FileDescriptor] = [], shutDownWithin grace: Duration = .zero) -> Configuration {
    Configuration(
        executable: .path("/bin/sh"), arguments: Arguments(["-c", script] + descriptors.map { descriptor in String(descriptor.rawValue) }),
        platformOptions: .session(shutDownWithin: grace).spawning(inheriting: descriptors))
}

private func first(of lines: any AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) -> String? {
    var lines = lines.makeAsyncIterator()
    return try await lines.next(isolation: #isolation)
}

private func all(_ lines: any AsyncSequence<String, ProcessError> & Sendable) async throws(ProcessError) -> [String] {
    var read: [String] = []
    try await lines.forEach { line in read.append(line) }
    return read
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ChildProcessTests {
    @Test(arguments: [(#"printf 'first\nlast\n' >&2; exit 3"#, TerminationStatus.exited(3), "first\nlast\n"), ("kill -TERM $$", .signaled(SIGTERM), "")])
    func failsWithTheStatusAndWholeStandardErrorOfItsChild(script: String, status: TerminationStatus, standardError: String) async throws {
        let failure = try await #require(throws: ProcessError.self) { try await shell(script).output() }
        let exit = try #require(failure[case: \.exit])
        expectNoDifference(exit.0, .path("/bin/sh"))
        #expect(exit.1 == status)
        expectNoDifference(exit.standardError, standardError)
    }

    @Test func returnsTheOutputOfAnAcceptedStatus() async throws {
        let output = try await shell("cat; exit 3").output(.data(limit: 16), input: .string("text")) { status in status == .exited(3) }
        expectNoDifference(output, Data("text".utf8))
    }

    @Test func splitsLinesAtTheirSeparatorAlone() async throws {
        let lines = try await shell(#"printf '{"text":"a\342\200\250b"}\n2\n'"#).lines(all)
        expectNoDifference(lines, ["{\"text\":\"a\u{2028}b\"}", "2"])
    }

    @Test(arguments: ["exec yes", "echo y; sleep 5; echo finished >&$0", "trap '' PIPE; while echo y; do :; done; exit 1"]) func endsAChildWhoseReaderHasTheLinesItWanted(script: String) async throws {
        let (readEnd, writeEnd) = try FileDescriptor.pipe()
        let reader = OwnedFileDescriptor(readEnd)
        let writer = OwnedFileDescriptor(writeEnd)
        let first = try await shell(script, inheriting: [writeEnd]).lines(first)
        try writer.close()
        let written = try await reader.descriptor.chunks().reduce(into: Data()) { written, chunk in written.append(chunk) }
        expectNoDifference(first, "y")
        expectNoDifference(String(decoding: written, as: UTF8.self), "")
    }

    @Test func failsWithTheSignalOfAChildThatWroteItsLastLine() async throws {
        let failure = try await #require(throws: ProcessError.self) { try await shell("echo y; kill -PIPE $$").lines(all) }
        expectNoDifference(failure[case: \.exit]?.1, .signaled(SIGPIPE))
    }

    @Test func keepsTheStandardErrorOfAChildFailingUnderItsReader() async throws {
        let failure = try await #require(throws: ProcessError.self) { try await shell("echo why >&2; exit 3").lines(all) }
        expectNoDifference(failure[case: \.exit]?.standardError, "why\n")
    }

    @Test func refusesALineOverItsLimit() async throws {
        let read: @Sendable (Int) async throws(ProcessError) -> [String] = { limit async throws(ProcessError) in try await shell("printf 12345").lines(maxLineBytes: limit, all) }
        #expect(try await read(5) == ["12345"])
        let failure = try await #require(throws: ProcessError.self) { try await read(4) }
        expectNoDifference(failure[case: \.subprocess]?.code, .outputLimitExceeded)
    }

    // --- [ENDINGS]

    private static let departures: [@Sendable () async throws(ProcessError) -> Void] = [
        {}, { () async throws(ProcessError) in throw .timedOut(.zero) },
        { () async throws(ProcessError) in
            unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            _ = await AsyncStream<Never>.makeStream().stream.first { _ in true }
        }
    ]

    @Test(arguments: departures) func endsWhatItsChildStartedThoughThatIgnoresTheRequest(leave: @escaping @Sendable () async throws(ProcessError) -> Void) async throws {
        let started = Deferred<ProcessInstance, Errno>()
        _ = await Task {
            await Result { () async throws(ProcessError) in
                try await shell("trap '' TERM; sleep 5 & trap - TERM; echo $!; wait", shutDownWithin: .seconds(5)).lines { lines async throws(ProcessError) in
                    let pid = try await first(of: lines).flatMap { line in pid_t(line) } ?? 0
                    started.resolve(with: Result { () throws(Errno) in try ProcessInstance(of: pid) })
                    try await leave()
                }
            }
        }.value
        let grandchild = try #require(await started.outcome()).get()
        let ended = await Task.withDeadline(in: .seconds(2)) { await Result(catching: grandchild.waitForExit) }
        #expect(ended != nil)
    }

    @Test(arguments: departures) func asksTheWholeSessionToEndBeforeItKillsIt(leave: @escaping @Sendable () async throws(ProcessError) -> Void) async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let script = "exec 2> /dev/null; trap 'wait; echo child >> \(log); exit' TERM; (trap 'echo grandchild >> \(log); exit' TERM; echo ready; sleep 5 & wait) & wait"
        _ = await Task {
            await Result { () async throws(ProcessError) in
                try await shell(script, shutDownWithin: .seconds(5)).lines { lines async throws(ProcessError) in
                    _ = try await first(of: lines)
                    try await leave()
                }
            }
        }.value
        let endings = try String(contentsOf: log.url, encoding: .utf8)
        expectNoDifference(endings, "grandchild\nchild\n")
    }

    @Test func asksACancelledChildOnce() async throws {
        let folder = try TemporaryFolder.current.path
        let requests = try await (0..<40).concurrentMap { index in
            let log = folder.appending(String(index))
            let script = "trap 'echo asked >> \(log)' TERM; echo ready; sleep 5 & wait; sleep 0.05; sleep 0.05"
            _ = await Task {
                await Result { () async throws(ProcessError) in
                    try await shell(script, shutDownWithin: .seconds(5)).lines { lines async throws(ProcessError) in
                        _ = try await first(of: lines)
                        try await Self.departures[2]()
                    }
                }
            }.value
            return try String(contentsOf: log.url, encoding: .utf8)
        }
        expectNoDifference(requests.filter { log in log != "asked\n" }, [])
    }

    @Test func startsNoChildForACancelledCaller() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        var command = shell("echo started > \(log)")
        command.platformOptions.teardownSequence = [.send(signal: .windowSizeChange, allowedDurationToNextStep: .seconds(5))]
        let start = Task { [command] in
            _ = await AsyncStream<Never>.makeStream().stream.first { _ in true }
            return await Result { () async throws(ProcessError) in try await command.output() }
        }
        start.cancel()
        let failure = try await #require(throws: ProcessError.self) { try await start.value.get() }
        #expect(failure.is(\.cancelled))
        #expect(!FileManager.default.fileExists(atPath: log.string))
    }

    @Test func reportsCancellationInPlaceOfTheSignalThatEndedItsChild() async throws {
        let (started, start) = AsyncStream<Void>.makeStream()
        let child = Task {
            await Result { () async throws(ProcessError) in try await shell("echo ready; exec sleep 60").lines { lines async throws(ProcessError) in try await lines.forEach { _ in start.yield() } } }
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
        expectNoDifference(failure[case: \.timedOut], .seconds(1))
        let ended = try #require(pid.withLock { held in held })
        expectNoDifference(kill(ended, 0), -1)
    }

    @Test func startsNoChildWithoutTime() async throws {
        let failure = try await #require(throws: ProcessError.self) { try await shell("exit 0").output(within: .zero) }
        expectNoDifference(failure[case: \.timedOut], .zero)
    }
}
