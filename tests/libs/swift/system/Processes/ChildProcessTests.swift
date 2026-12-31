internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private let silencedOutputs = "printf out; printf err >&2; exec 1>&- 2>&-; read -r hold <&$0; exit 3"

private struct RefusedOutput: OutputProtocol {
    let maxSize = 16

    func output(from _: RawSpan) throws -> Int { throw Errno.ioError }
}

private struct Producer: InputProtocol {
    let failure: Errno?

    func write(with writer: StandardInputWriter) async throws {
        _ = try await writer.write("ready\n")
        try failure?.raise()
        try await Task.waitForCancellation()
    }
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
                    case .cancelled: Task.cancelCurrent()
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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ChildProcessTests {

    // --- [LAUNCH]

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

    @Test func startsNoChildWithoutTime() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let failure = try await #require(throws: ProcessError.self) { try await shell("echo started > \(log)").output(within: .zero) }
        expectNoDifference(failure[case: \.timedOut], .zero)
        #expect(!FileManager.default.fileExists(atPath: log.string))
    }

    @Test func startsNoChildForACallerCancelledDuringItsSetup() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let (entered, proceed) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        var command = shell("echo started > \(log)")
        unsafe command.platformOptions.preSpawnProcessConfigurator = { _, _ in
            entered.resolve()
            _ = proceed.wait()
        }
        let child = Task { [command] in try await command.run(input: .none) { _ async throws(ProcessError) in } }
        _ = await entered.wait()
        child.cancel()
        proceed.resolve()
        let failure = await #expect(throws: ProcessError.self) { try await child.value }
        expectNoDifference(failure?.is(\.cancelled), true)
        #expect(!FileManager.default.fileExists(atPath: log.string))
    }

    @Test func aRefusedSetupReachesTheCallerAsItWasThrown() async throws {
        var command = shell(":")
        unsafe command.platformOptions.preSpawnProcessConfigurator = { _, _ in throw Errno.permissionDenied }
        let failure = await #expect(throws: ProcessError.self) { try await command.output(.discarded) }
        expectNoDifference(failure?[case: \.system], .permissionDenied)
    }

    @Test(arguments: [true, false]) func aLaunchWithoutItsFolderOrProgramFails(missesFolder: Bool) async throws {
        let missing = try TemporaryFolder.current.path.appending("missing")
        var command = shell(":")
        command.workingDirectory = missesFolder ? missing : nil
        command.executable = missesFolder ? command.executable : .path(missing)
        let failure = await #expect(throws: ProcessError.self) { try await command.run(input: .none) { _ async throws(ProcessError) in Issue.record("Entered without a child") } }
        expectNoDifference(failure?.is(\.subprocess), true)
    }

    @Test(arguments: [1, 2]) func aLaunchWithoutRoomForItsPipesNeverEntersItsBody(availablePipes: Int) async {
        await #expect(processExitsWith: .success) { [availablePipes] in
            let command = Configuration(executable: .path("/bin/sh"), arguments: ["-c", ":"])
            let failure = await #expect(throws: ProcessError.self) {
                try await ExitTest.current?.withFileDescriptorLimit(allowingPipes: availablePipes) {
                    try await command.run(input: .inputWriter) { _ async throws(ProcessError) in Issue.record("Entered without a child") }
                }
            }
            expectNoDifference(failure?[case: \.system] ?? failure?[case: \.subprocess]?.underlyingError, .tooManyOpenFiles)
        }
    }

    @Test func aGroupNoProcessCanHoldIsRefusedBeforeAnythingOpens() async {
        await #expect(processExitsWith: .success) {
            let input = try OwnedPipe()
            var command = Configuration(executable: .path("/bin/sh"), arguments: ["-c", ":"])
            command.platformOptions.processGroupID = -1
            unsafe command.platformOptions.preSpawnProcessConfigurator = { _, _ in Issue.record("Set up a refused launch") }
            let failures = try await ExitTest.current?.withFileDescriptorLimit(allowingPipes: 0) {
                [
                    await #expect(throws: ProcessError.self) { try await command.output(.discarded) },
                    await #expect(throws: ProcessError.self) { try await command.run(input: .none) { _ async throws(ProcessError) in } },
                    await #expect(throws: ProcessError.self) { _ = try await command.session(input: input.takeReader(), exitGrace: .zero, diagnostics: { _ in }) { _, _ in } }
                ]
            }
            expectNoDifference(failures?.map { failure in failure?[case: \.system] }, Array(repeating: .invalidArgument, count: 3))
        }
    }

    // --- [INPUT]

    @Test func aPrefixEndsItsChildBeforeItsInputCloses() async throws {
        var statuses: [TerminationStatus] = []
        let run = try await shell("echo ready; cat; exit 3").run(
            input: .inputWriter,
            accepting: { status in
                statuses.append(status)
                return true
            }, body: { pipes async throws(ProcessError) in try await ProcessError.catching { try await pipes.standardOutput.first { _ in true } } })
        expectNoDifference(run.closureResult, Data("ready\n".utf8))
        expectNoDifference(statuses, [])
    }

    @Test func aFailedBodyClosesTheInputItsChildStillReads() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let command = shell("trap '' TERM; echo ready; cat; echo ended > \(log)", shutDownWithin: .seconds(5))
        let failure = await #expect(throws: ProcessError.self) {
            try await command.run(input: .inputWriter) { pipes async throws(ProcessError) -> Void in
                _ = try await ProcessError.catching { try await pipes.standardOutput.first { _ in true } }
                throw .system(.permissionDenied)
            }
        }
        expectNoDifference(failure?[case: \.system], .permissionDenied)
        expectNoDifference(try String(contentsOf: log.url, encoding: .utf8), "ended\n")
    }

    @Test(arguments: [true, false]) func inputEndsBeforeTheStatusIsAwaited(finished: Bool) async throws {
        let command = shell("cat; echo eof")
        let result = try await command.run(input: .inputWriter, output: .string(limit: 12), error: .discarded) { child async throws(ProcessError) in
            try await ProcessError.catching {
                _ = try await child.standardInputWriter.write("text\n")
                try await (finished ? child.standardInputWriter : nil)?.finish()
            }
        }
        expectNoDifference(result.standardOutput, "text\neof\n")
        expectNoDifference(result.terminationStatus, .exited(0))
        try await command.output(.sequence, input: .inputWriter)
    }

    @Test func inputPastThePipeCapacityFillsBothOutputs() async throws {
        let bytes = Data(repeating: 0x61, count: Configuration.outputByteLimit + 1)
        let result = try await shell("tee /dev/stderr").run(input: .data(bytes), output: .data(limit: bytes.count), error: .bytes(limit: bytes.count)) { _ async throws(ProcessError) in }
        #expect(result.standardOutput == bytes)
        #expect(result.standardError.elementsEqual(bytes))
    }

    @Test(arguments: [(nil, "ready\n"), (.ioError, nil)] as [(Errno?, String?)]) func aProducerEndedByItsChildFailsNothing(failure: Errno?, output: String?) async throws {
        let result = await Result { () async throws(ProcessError) in try await shell("read -r line; echo $line").output(input: Producer(failure: failure)) }
        expectNoDifference(result[case: \.success] ?? nil, output)
        expectNoDifference(result[case: \.failure]?[case: \.system], failure)
    }

    // --- [OUTPUT]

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

    @Test(arguments: ["exec yes", "echo y; read -r hold <&$1; echo finished >&$0", "trap '' PIPE; while echo y; do :; done; exit 1"]) func endsAChildWhoseReaderHasTheLinesItWanted(
        script: String
    ) async throws {
        let (log, hold) = (try OwnedPipe(), try OwnedPipe())
        defer { hold.close() }
        let first = try await shell(script, inheriting: [log.writer, hold.reader]).lines(first)
        try log.closeWriter()
        let written = try await log.reader.chunks().reduce(into: Data()) { written, chunk in written.append(chunk) }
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

    @Test(
        arguments: [
            ("printf 12345", 4, nil), ("printf 12345", 5, ["12345"]), ("printf '12345\\n'", 5, nil), ("printf '12345\\n'", 6, ["12345"]), (":", 0, []), ("printf '\\n'", 0, nil),
            ("printf '\\303'; printf '\\251\\n'", 3, ["é"]), ("printf 'a\\r'; printf '\\nb\\n'", 3, ["a\r", "b"])
        ] as [(String, Int, [String]?)]) func refusesALineOverItsLimitCountingItsSeparator(script: String, limit: Int, expected: [String]?) async throws
    {
        let read = await Result { () async throws(ProcessError) in try await shell(script).lines(maxLineBytes: limit, all) }
        expectNoDifference(read[case: \.success], expected)
        expectNoDifference(read[case: \.failure]?[case: \.subprocess]?.code, expected == nil ? .outputLimitExceeded : nil)
    }

    @Test(arguments: [(4, nil), (5, Data("12345".utf8))] as [(Int, Data?)]) func refusesOutputOverItsLimit(limit: Int, expected: Data?) async throws {
        let output = await Result { () async throws(ProcessError) in try await shell("printf 12345").output(.data(limit: limit)) }
        expectNoDifference(output[case: \.success], expected)
        expectNoDifference(output[case: \.failure]?[case: \.subprocess]?.code, expected == nil ? .outputLimitExceeded : nil)
    }

    @Test func anOverflowEndsAChildOfTheCallersGroupThatStillRuns() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let command = Configuration(
            executable: .path("/bin/sh"), arguments: ["-c", "printf 12345; read -r hold <&$0", String(hold.reader.rawValue)], platformOptions: PlatformOptions().spawning(inheriting: [hold.reader]))
        let read = await Task.withDeadline(in: .seconds(5)) { await Result { () async throws(ProcessError) in try await command.output(.data(limit: 4)) } }
        expectNoDifference(read?.failure?[case: \.subprocess]?.code, .outputLimitExceeded)
    }

    // --- [COMPLETION]

    @Test(arguments: [0, 1, 2]) func onlyTheEndOfBothStreamsWaitsForTheExit(ends: Int) async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        var statuses: [TerminationStatus] = []
        let run = try await shell(silencedOutputs, inheriting: [hold.reader]).run(
            input: .none,
            accepting: { status in
                statuses.append(status)
                return status == .exited(3)
            },
            body: { pipes async throws(ProcessError) in
                try await ProcessError.catching {
                    let read = try await [pipes.standardOutput, pipes.standardError].prefix(ends).async.reduce(into: [String]()) { read, stream in
                        read.append(String(decoding: try await stream.reduce(into: Data()) { data, chunk in data.append(chunk) }, as: UTF8.self))
                    }
                    try hold.send(ends == 2 ? "\n" : "")
                    return read
                }
            })
        expectNoDifference(run.closureResult, Array(["out", "err"].prefix(ends)))
        expectNoDifference(statuses, ends == 2 ? [.exited(3)] : [])
    }

    @Test(arguments: [true, false]) func rawStreamsAskTheirCallerOnceWhetherTheyEnded(ended: Bool) async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        var (answers, statuses): ([Int?], [TerminationStatus]) = ([], [])
        let run = try await shell(silencedOutputs, inheriting: [hold.reader]).run(
            input: .none, output: .sequence, error: .sequence,
            accepting: { status in
                statuses.append(status)
                return true
            },
            streamsExhausted: { answer in
                answers.append(answer)
                return ended
            },
            body: { execution async throws(ProcessError) -> Int? in
                try await ProcessError.catching {
                    try await [execution.standardOutput, execution.standardError].async.forEach { stream in try await stream.forEach { _ in } }
                    try hold.send(ended ? "\n" : "")
                }
                return nil
            })
        #expect(run.closureResult == nil)
        expectNoDifference(answers, [nil])
        expectNoDifference(statuses, ended ? [.exited(3)] : [])
    }

    @Test func aSearchThatFindsNothingWaitsForLateDiagnosticsAndTheStatus() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let failure = await #expect(throws: ProcessError.self) {
            try await shell("echo found; exec 1>&-; read -r hold <&$0; echo late >&2; exit 3", inheriting: [hold.reader]).lines { lines async throws(ProcessError) in
                try await lines.forEach { _ in }
                try ProcessError.catching { try hold.send("\n") }
            }
        }
        expectNoDifference(failure?[case: \.exit]?.1, .exited(3))
        expectNoDifference(failure?[case: \.exit]?.standardError, "late\n")
    }

    @Test func aLeaderThatEndedKeepsItsStatusWhenItsOutputIsReadInPart() async throws {
        var statuses: [TerminationStatus] = []
        let run = try await shell("echo prefix; echo unread; exit 3").run(
            input: .none,
            accepting: { status in
                statuses.append(status)
                return status == .exited(3)
            },
            body: { pipes async throws(ProcessError) in
                let watch = TerminationStatus.observe(pipes.execution.processIdentifier, finishing: [])
                _ = await watch.exit.wait()
                await watch.end()
                return try await ProcessError.catching { try await pipes.standardOutput.first { _ in true } }
            })
        #expect(run.closureResult?.starts(with: "prefix\n".utf8) == true)
        expectNoDifference(run.terminationStatus, .exited(3))
        expectNoDifference(statuses, [.exited(3)])
    }

    @Test(arguments: [false, true]) func anOverflowOfStandardErrorIsReportedAtTheExitUnlessCancelledBefore(cancels: Bool) async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let hold = try OwnedPipe()
        defer { hold.close() }
        let script = "trap 'echo asked >> \(log); exit 0' TERM; printf 123456 >&2; exec 1>&-; read -r hold <&$0"
        let command = shell(script, inheriting: [hold.reader], shutDownWithin: .seconds(2))
        let drained = Deferred<Void, Never>()
        let child = Task {
            try await command.lines(errorLimit: 5) { lines async throws(ProcessError) in
                defer { drained.resolve() }
                try await lines.forEach { _ in }
            }
        }
        _ = await drained.wait()
        let end: () throws -> Void = cancels ? child.cancel : { try hold.send("\n") }
        try end()
        let failure = await #expect(throws: ProcessError.self) { try await child.value }
        expectNoDifference(failure?.is(\.cancelled), cancels)
        expectNoDifference(failure?[case: \.subprocess]?.code, cancels ? nil : .outputLimitExceeded)
        expectNoDifference(try log.url.contents(), cancels ? Data("asked\n".utf8) : nil)
    }

    @Test(arguments: [(.permissionDenied, .permissionDenied), (nil, .ioError)] as [(Errno?, Errno)]) func aFailureOfTheBodyComesBeforeOneOfItsConversion(thrown: Errno?, reported: Errno) async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let failure = await #expect(throws: ProcessError.self) {
            try await shell("printf x; echo ready >&2; read -r hold <&$0", inheriting: [hold.reader]).run(input: .none, output: RefusedOutput(), error: .sequence) { child async throws(ProcessError) in
                _ = try await ProcessError.catching { try await child.standardError.first { _ in true } }
                try thrown.map(ProcessError.system)?.raise()
            }
        }
        expectNoDifference(failure?[case: \.system], reported)
    }

    // --- [ENDINGS]

    @Test(arguments: Departure.allCases) fileprivate func endsTheDescendantThatIgnoresTermination(departure: Departure) async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let command = shell(#"/bin/sh -c 'trap "" TERM; echo $$; read -r hold' <&$0 & wait"#, inheriting: [hold.reader], shutDownWithin: .seconds(2))
        let descendant = try await departure.read(command) { line in try ProcessInstance(of: #require(pid_t(line))) }
        let exited = try await Task.withDeadline(in: .seconds(2)) { () async throws(Errno) in try await descendant.waitForExit() }
        _ = try #require(exited)
        #expect(descendant.hasExited)
    }

    @Test(arguments: Departure.allCases) fileprivate func asksTheWholeSessionToEndBeforeItKillsIt(departure: Departure) async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let hold = try OwnedPipe()
        defer { hold.close() }
        let script = "exec 2> /dev/null; trap 'wait; echo child >> \(log); exit' TERM; (trap 'echo grandchild >> \(log); exit' TERM; cat <&$0 & echo ready; wait) & wait"
        let marker = try await departure.read(shell(script, inheriting: [hold.reader], shutDownWithin: .seconds(2))) { $0 }
        expectNoDifference(marker, "ready")
        expectNoDifference(try String(contentsOf: log.url, encoding: .utf8), "grandchild\nchild\n")
    }

    @Test func asksACancelledChildOnce() async throws {
        let log = try TemporaryFolder.current.path.appending("log")
        let hold = try OwnedPipe()
        defer { hold.close() }
        let script = "trap 'echo asked >> \(log)' TERM; cat <&$0 & echo ready; wait; sleep 0.05; sleep 0.05"
        let marker = try await Departure.cancelled.read(shell(script, inheriting: [hold.reader], shutDownWithin: .seconds(2))) { $0 }
        expectNoDifference(marker, "ready")
        expectNoDifference(try String(contentsOf: log.url, encoding: .utf8), "asked\n")
    }

    @Test(arguments: [(nil, false, false), (nil, true, true), (0, false, true), (0, true, true), (7, false, false), (7, true, false)] as [(pid_t?, Bool, Bool)]) func ownsTheGroupItsChildLeadsAlone(
        id: pid_t?, createsSession: Bool, isOwned: Bool
    ) {
        var options = PlatformOptions()
        (options.processGroupID, options.createSession) = (id, createsSession)
        expectNoDifference(options.group, isOwned ? .own : .shared)
    }

    @Test func endsAChildOfTheCallersGroupPastAStepForAGroupItNeverLed() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        var options = PlatformOptions()
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .zero)]
        let command = Configuration(
            executable: .path("/bin/sh"), arguments: ["-c", "echo $$; read -r hold <&$0", String(hold.reader.rawValue)], platformOptions: options.spawning(inheriting: [hold.reader]))
        let child = try await Departure.cancelled.read(command) { line in try ProcessInstance(of: #require(pid_t(line))) }
        expectNoDifference(try child.presence(), .gone)
    }

    @Test func cancellationEndsAChildItsCallerStillHolds() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let command = shell("echo $$; read -r hold <&$0", inheriting: [hold.reader])
        let child = Task {
            try await command.run(input: .none) { pipes async throws(ProcessError) in
                try await ProcessError.catching {
                    let process = try await started(on: pipes.standardOutput)
                    Task.cancelCurrent()
                    _ = try await withTaskCancellationShield { try await process.waitForExit() }
                }
            }
        }
        let failure = await #expect(throws: ProcessError.self) { try await child.value }
        expectNoDifference(failure?.is(\.cancelled), true)
    }

    @Test(arguments: [false, true]) func aLeaderRefusedOrCancelledAtItsExitLeavesNoDescendant(cancels: Bool) async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let command = shell(#"/bin/sh -c 'trap "" TERM; echo $$; read -r hold' <&$0 & read -r release; exit 3"#, inheriting: [hold.reader])
        let descendant = Deferred<ProcessInstance, Never>()
        let endings: [@Sendable () -> Void] = cancels ? [{ Task.cancelCurrent() }] : []
        let child = Task {
            try await command.run(
                input: .inputWriter,
                accepting: { _ in
                    endings.forEach { end in end() }
                    return cancels
                }
            ) { pipes async throws(ProcessError) in
                try await ProcessError.catching {
                    descendant.resolve(try await started(on: pipes.standardOutput))
                    _ = try await pipes.execution.standardInputWriter.write("\n")
                    try await [pipes.standardOutput, pipes.standardError].async.forEach { stream in try await stream.forEach { _ in } }
                }
            }
        }
        let failure = await #expect(throws: ProcessError.self) { try await child.value }
        expectNoDifference(failure?.is(\.cancelled), cancels)
        expectNoDifference(failure?[case: \.exit]?.1, cancels ? nil : .exited(3))
        let exited = try await Task.withDeadline(in: .seconds(2)) { () async throws(Errno) in try await descendant.wait().get().waitForExit() }
        #expect(exited != nil)
    }

    @Test func drainsBothPipesWhenAnAcceptedLeaderExitsBeforeItsDescendant() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let command = shell("/bin/sh -c 'printf diagnostic >&2; echo $$; read -r hold' <&$0 & read -r release && exit 3", inheriting: [hold.reader])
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
        hold.close()
        _ = try await descendant.waitForExit()
        #expect(descendant.hasExited)
    }

    @Test func aDescendantThatNeverStopsWritingCannotHoldBackTheEndOfItsLeader() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let script = #"/bin/sh -c 'trap "" PIPE; echo $$; printf diagnostic >&2; exec 3>&2; while printf x && printf y >&3; do :; done 2>/dev/null; read -r hold' <&$0 & read -r release; exit 3"#
        let command = shell(script, inheriting: [hold.reader])
        let read = try await Task.withDeadline(in: .seconds(5)) { () async throws(ProcessError) in
            try await command.run(input: .inputWriter, accepting: { $0 == .exited(3) }) { pipes async throws(ProcessError) in
                try await ProcessError.catching {
                    var output = Data()
                    _ = try await pipes.standardOutput.first { chunk in
                        output.append(chunk)
                        return output.contains(UInt8(ascii: "\n"))
                    }
                    let pid = try #require(pid_t(String(decoding: output.prefix { byte in byte != UInt8(ascii: "\n") }, as: UTF8.self)))
                    let descendant = try ProcessInstance(of: pid)
                    _ = try await pipes.execution.standardInputWriter.write("\n")
                    try await pipes.standardOutput.forEach { _ in }
                    let error = try await pipes.standardError.reduce(into: Data()) { data, chunk in data.append(chunk) }
                    return (descendant, error)
                }
            }
        }
        let (descendant, error) = try #require(read).closureResult
        #expect(error.starts(with: "diagnostic".utf8))
        expectNoDifference(try descendant.presence(), .living)
        hold.close()
        _ = try await descendant.waitForExit()
    }

    @Test func endsItsChildAtTheTimeLimit() async throws {
        let (echoed, hold) = (try OwnedPipe(), try OwnedPipe())
        defer {
            echoed.close()
            hold.close()
        }
        let child = Deferred<ProcessInstance, Never>()
        let clock = HeldClock { _ in child.resolve(try await started(on: echoed.reader.chunks())) }
        let command = shell("echo $$; read -r hold <&$0", inheriting: [hold.reader])
        let failure = await #expect(throws: ProcessError.self) { try await command.output(.fileDescriptor(echoed.writer, closeAfterSpawningProcess: false), within: .seconds(1), clock: clock) }
        expectNoDifference(failure?[case: \.timedOut], .seconds(1))
        let process = try #require(child.result?.get())
        expectNoDifference(try process.presence(), .gone)
    }

    // --- [SESSIONS]

    @Test(arguments: [("exit 3", .seconds(5), .exited(3)), ("read -r hold <&$0", .zero, .signaled(SIGTERM))] as [(String, Duration, TerminationStatus)])
    func aSessionReportsHowItsServerEndedWithinItsGrace(ending: String, grace: Duration, status: TerminationStatus) async throws {
        let (input, hold) = (try OwnedPipe(), try OwnedPipe())
        defer { hold.close() }
        try input.send("text\n")
        let command = shell("read -r line; echo why >&2; echo $line; \(ending)", inheriting: [hold.reader], shutDownWithin: .seconds(2))
        let session = try await command.session(
            input: input.takeReader(), exitGrace: grace, diagnostics: { chunks in await chunks.results().reduce(into: Data()) { data, chunk in data.append(chunk[case: \.success] ?? Data()) } },
            { _, chunks in await chunks.results().first { _ in true } })
        expectNoDifference(session.value, .success(Data("text\n".utf8)))
        expectNoDifference(session.diagnostics, Data("why\n".utf8))
        expectNoDifference(session.status, status)
        #expect(session.failures.isEmpty)
    }
}
