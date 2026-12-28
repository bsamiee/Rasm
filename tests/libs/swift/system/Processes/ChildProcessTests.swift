internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Processes
internal import Subprocess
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

private func started(on chunks: ThrowingStream<Data, Errno>) async throws -> ProcessInstance {
    var line = Data()
    let end = try await chunks.first { chunk in
        line.append(chunk)
        return line.last == UInt8(ascii: "\n")
    }
    _ = try #require(end)
    let pid = try #require(pid_t(String(decoding: line.dropLast(), as: UTF8.self)))
    return try ProcessInstance(of: pid)
}

private enum Departure: CaseIterable, Sendable {
    case returned
    case failed
    case cancelled

    func read<Value: Sendable>(_ command: Configuration, ready: @escaping @Sendable (String) throws -> Value) async throws -> Value {
        let completion = await Task.withDeadline(in: .seconds(5)) {
            var observed: Value?
            let result = await Result { () async throws(ProcessError) in
                try await command.lines { lines async throws(ProcessError) in
                    let line = try await first(of: lines)
                    observed = try ProcessError.catching { try ready(#require(line)) }
                    switch self {
                    case .returned: return
                    case .failed: throw .timedOut(.zero)
                    case .cancelled: unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
                    }
                }
            }
            return (observed, result)
        }
        let (observed, outcome) = try #require(completion)
        switch (self, outcome) {
        case (.returned, .success), (.failed, .failure(.timedOut(.zero))), (.cancelled, .failure(.cancelled)): ()
        case (_, .failure(let error)): throw error
        default: Issue.record("The line reader returned successfully after \(self)")
        }
        return try #require(observed)
    }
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

    @Test(arguments: Departure.allCases) fileprivate func endsTheDescendantThatIgnoresTermination(departure: Departure) async throws {
        let (readEnd, writeEnd) = try FileDescriptor.pipe(options: .closeOnExec)
        let reader = OwnedFileDescriptor(readEnd)
        let writer = OwnedFileDescriptor(writeEnd)
        let command = shell(#"/bin/sh -c 'trap "" TERM; echo $$; read -r hold' <&$0 & wait"#, inheriting: [reader.descriptor], shutDownWithin: .seconds(2))
        let descendant = try await departure.read(command) { line in try ProcessInstance(of: #require(pid_t(line))) }
        let exited = try await Task.withDeadline(in: .seconds(2)) { () async throws(Errno) in try await descendant.waitForExit() }
        _ = try #require(exited)
        #expect(descendant.hasExited)
        try writer.close()
    }

    @Test(arguments: Departure.allCases) fileprivate func asksTheWholeSessionToEndBeforeItKillsIt(departure: Departure) async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let script = "exec 2> /dev/null; trap 'wait; echo child >> \(log); exit' TERM; (trap 'echo grandchild >> \(log); exit' TERM; sleep 60 & echo ready; wait) & wait"
        let marker = try await departure.read(shell(script, shutDownWithin: .seconds(2))) { $0 }
        expectNoDifference(marker, "ready")
        expectNoDifference(try String(contentsOf: log.url, encoding: .utf8), "grandchild\nchild\n")
    }

    @Test func asksACancelledChildOnce() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let script = "trap 'echo asked >> \(log)' TERM; sleep 60 & echo ready; wait; sleep 0.05; sleep 0.05"
        let marker = try await Departure.cancelled.read(shell(script, shutDownWithin: .seconds(2))) { $0 }
        expectNoDifference(marker, "ready")
        expectNoDifference(try String(contentsOf: log.url, encoding: .utf8), "asked\n")
    }

    @Test func startsNoChildForACancelledCaller() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        var command = shell("echo started > \(log)")
        command.platformOptions.teardownSequence = [.send(signal: .windowSizeChange, allowedDurationToNextStep: .seconds(5))]
        let start = Task { [command] in
            _ = await AsyncStream<Void>.makeStream().stream.first { _ in true }
            return await Result { () async throws(ProcessError) in try await command.output() }
        }
        start.cancel()
        let failure = try await #require(throws: ProcessError.self) { try await start.value.get() }
        #expect(failure.is(\.cancelled))
        #expect(!FileManager.default.fileExists(atPath: log.string))
    }

    @Test func reportsCancellationInPlaceOfTheSignalThatEndedItsChild() async throws {
        let (started, start) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let child = Task {
            defer { start.finish() }
            return await Result { () async throws(ProcessError) in
                try await shell("echo ready; exec sleep 60").run(input: .none) { pipes async throws(ProcessError) in
                    try await ProcessError.catching {
                        var line = Data()
                        try await pipes.standardOutput.forEach { chunk in
                            line.append(chunk)
                            switch line.last {
                            case UInt8(ascii: "\n")?: start.yield(line)
                            default: break
                            }
                        }
                    }
                }
            }
        }
        let marker = await started.first { _ in true }
        child.cancel()
        let failure = try await #require(throws: ProcessError.self) { try await child.value.get() }
        #expect(failure.is(\.cancelled))
        expectNoDifference(marker, Data("ready\n".utf8))
    }

    @Test func drainsBothPipesWhenAnAcceptedLeaderExitsBeforeItsDescendant() async throws {
        let (readEnd, writeEnd) = try FileDescriptor.pipe(options: .closeOnExec)
        let reader = OwnedFileDescriptor(readEnd)
        let writer = OwnedFileDescriptor(writeEnd)
        let command = shell("/bin/sh -c 'printf diagnostic >&2; echo $$; read -r hold' <&$0 & read -r release && exit 3", inheriting: [reader.descriptor])
        let read = try await Task.withDeadline(in: .seconds(5)) { () async throws(ProcessError) in
            try await command.run(input: .inputWriter, accepting: { $0 == .exited(3) }) { pipes async throws(ProcessError) in
                try await ProcessError.catching {
                    let descendant = try await started(on: pipes.standardOutput)
                    _ = try await pipes.execution.standardInputWriter.write("\n")
                    let remaining = try await pipes.standardOutput.first { _ in true }
                    let error = try await pipes.standardError.reduce(into: Data()) { data, chunk in data.append(chunk) }
                    return (descendant, remaining, error)
                }
            }
        }
        let result = try #require(read)
        let (descendant, remaining, error) = result.closureResult
        expectNoDifference(result.terminationStatus, .exited(3))
        expectNoDifference(remaining, nil)
        expectNoDifference(error, Data("diagnostic".utf8))
        expectNoDifference(try descendant.presence(), .living)
        try writer.close()
        _ = try await descendant.waitForExit()
        #expect(descendant.hasExited)
    }

    @Test func endsItsChildAtTheTimeLimit() async throws {
        let (readEnd, writeEnd) = try FileDescriptor.pipe(options: .closeOnExec)
        let reader = OwnedFileDescriptor(readEnd)
        let child = Deferred<ProcessInstance, Never>()
        let chunks = reader.descriptor.chunks()
        let clock = HeldClock { _ in child.resolve(try await started(on: chunks)) }
        let command = shell("echo $$; exec sleep 60")
        let failure = try await #require(throws: ProcessError.self) { try await command.output(.fileDescriptor(writeEnd, closeAfterSpawningProcess: true), within: .seconds(1), clock: clock) }
        expectNoDifference(failure[case: \.timedOut], .seconds(1))
        try #require(child.isResolved)
        let process = try await child.value()
        expectNoDifference(try process.presence(), .gone)
    }

    @Test func startsNoChildWithoutTime() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let failure = try await #require(throws: ProcessError.self) { try await shell("echo started > \(log)").output(within: .zero) }
        expectNoDifference(failure[case: \.timedOut], .zero)
        #expect(!FileManager.default.fileExists(atPath: log.string))
    }
}
