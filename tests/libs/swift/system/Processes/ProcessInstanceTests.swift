internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private func openSocket(_ kind: Int32) throws(Errno) -> OwnedFileDescriptor { OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { socket(AF_INET, kind, 0) })) }

private func withLoopback<Value>(port: in_port_t = 0, _ call: (UnsafeMutablePointer<sockaddr>, UnsafeMutablePointer<socklen_t>) -> Value) -> (value: Value, port: in_port_t) {
    var address = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    (address.sin_len, address.sin_family, address.sin_addr.s_addr, address.sin_port) = (UInt8(length), sa_family_t(AF_INET), INADDR_LOOPBACK.bigEndian, port.bigEndian)
    let value = withUnsafeMutablePointer(to: &address) { address in unsafe address.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in unsafe call(address, &length) } }
    return (value, in_port_t(bigEndian: address.sin_port))
}

private func bindLoopback(_ socket: Int32) throws(Errno) -> in_port_t {
    _ = try fileCall { unsafe withLoopback { address, length in unsafe Darwin.bind(socket, address, length.pointee) }.value }
    return unsafe withLoopback { address, length in unsafe getsockname(socket, address, length) }.port
}

private func shieldedFromSignals<Value>(_ body: () throws -> Value) throws -> Value {
    var (every, earlier) = (sigset_t(), sigset_t())
    _ = unsafe sigfillset(&every)
    _ = unsafe pthread_sigmask(SIG_BLOCK, &every, &earlier)
    let ignored = Darwin.signal(SIGUSR2, SIG_IGN)
    defer {
        _ = Darwin.signal(SIGUSR2, ignored)
        _ = unsafe pthread_sigmask(SIG_SETMASK, &earlier, nil)
    }
    return try body()
}

private final class HeldChild: Sendable {
    let process: ProcessInstance
    let exit: Deferred<ProcessExit, Never>
    private let input: Mutex<OwnedFileDescriptor?>

    init(_ script: String = "exit 3", environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false) throws {
        let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
        let reader = OwnedFileDescriptor(reading)
        let writer = OwnedFileDescriptor(writing)
        _ = try fileCall { fcntl(writer.descriptor.rawValue, F_SETNOSIGPIPE, 1) }
        (process, exit) = try ProcessInstance.spawn(
            executable: "/bin/sh", arguments: ["-c", "read -r input || exit 1; " + script], environment: environment, workingDirectory: workingDirectory, createSession: createSession,
            input: reader.descriptor)
        input = Mutex(writer)
    }

    func send(_ line: String = "") throws { _ = try input.withLock { writer in try writer?.descriptor.writeAll("\(line)\n".utf8) } }

    func closeAndWait() {
        input.withLock { writer in writer = nil }
        _ = exit.wait()
    }

    func finish() async {
        input.withLock { writer in writer = nil }
        await withTaskCancellationShield { _ = await exit.outcome() }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ProcessInstanceTests {
    @Test func listsTheListeningTCPPortsAlone() throws {
        let listener = try openSocket(SOCK_STREAM)
        let client = try openSocket(SOCK_STREAM)
        let datagram = try openSocket(SOCK_DGRAM)
        let (listening, sending) = (try bindLoopback(listener.descriptor.rawValue), try bindLoopback(datagram.descriptor.rawValue))
        _ = try fileCall { listen(listener.descriptor.rawValue, 1) }
        _ = try fileCall { unsafe withLoopback(port: listening) { address, length in unsafe connect(client.descriptor.rawValue, address, length.pointee) }.value }
        let connected = unsafe withLoopback { address, length in unsafe getsockname(client.descriptor.rawValue, address, length) }.port
        let listed = try ProcessInstance.current().listeningPorts()
        expectNoDifference(Set(listed).intersection([listening, sending, connected]), [listening])
        expectNoDifference(listed, listed.sorted())
    }

    @Test func readsTheArgumentsAndEnvironmentAChildStartedWith() async throws {
        let executable = try ProcessInstance.current().executable()
        let environment: [Environment.Key: String] = ["EMPTY": "", "FOO": "bar", "LINES": "a\nb=c"]
        let command = Configuration(executable: .path(executable), arguments: ["", "-i"], environment: .custom(environment), platformOptions: PlatformOptions().spawning(startSuspended: true))
        let isKilled = { (status: TerminationStatus) in status == .signaled(SIGKILL) }
        let invocation = try await command.run(input: .none, output: .discarded, error: .discarded, accepting: isKilled) { child async throws(ProcessError) in
            try ProcessError.catching {
                let read = try ProcessInstance(of: child.processIdentifier.value).invocation()
                try child.send(signal: .kill)
                return read
            }
        }.closureResult
        expectNoDifference(invocation, .init(arguments: [executable.string, "", "-i"], environment: environment))
    }

    @Test(arguments: 5...9) func readsTheOneArgumentOfAProgramThatHidesItsOwn(length: Int) throws {
        let path = Array(repeating: UInt8(ascii: "p"), count: length)
        let area = withUnsafeBytes(of: Int32(1)) { count in unsafe Array(count) } + path + [0, 0] + path + [0]
        expectNoDifference(try ProcessInstance.parseInvocation(from: area), .init(arguments: [String(decoding: path, as: UTF8.self)], environment: nil))
    }

    @Test func knowsAndNamesAProcessOfAnotherUser() throws {
        expectNoDifference(ProcessInstance.name(of: 1), "launchd")
        expectNoDifference(try ProcessInstance(of: 1).presence(), .living)
    }

    @Test func namesEachDeviceForItsOwnCaller() throws {
        let devices = try ["null", "zero", "random"].map { name in (name, try FilePath("/dev").appending(name).stat().specialDeviceID.rawValue) }
        let wrong = Mutex<[String?]>([])
        DispatchQueue.concurrentPerform(iterations: 200) { turn in
            let (name, device) = devices[turn % devices.count]
            let read = ProcessInstance.terminalName(of: device)
            wrong.withLock { names in names += read == name ? [] : [read] }
        }
        expectNoDifference(wrong.withLock(\.self), [])
    }

    // --- [ENUMERATION]

    @Test func leavesOutANumberThatLeftTheListWhileItsProcessWasLookedUp() throws {
        let (own, parent) = (getpid(), getppid())
        var lists = [[own, parent], [own]]
        expectNoDifference(try ProcessInstance.listed { () throws(Errno) in lists.removeFirst() }, [try .current()])
    }

    @Test func listsAChildInEachScopeThatHoldsItUntilItEnds() async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        let (child, own) = (held.process, try ProcessInstance.current())
        let scopes: [ProcessInstance.Scope] = [.everyone, .user(), .children(of: own), .group(of: own), .opening("/dev/null")]
        let isListed = { try scopes.map { scope in try ProcessInstance.all(in: scope).contains(child) } }
        expectNoDifference(try isListed(), [true, true, true, true, true])
        expectNoDifference(try [.user(geteuid() + 1), .children(of: child)].map { scope in try ProcessInstance.all(in: scope).contains(child) }, [false, false])
        let executable = try child.executable()
        expectNoDifference(try ProcessInstance.all(in: .children(of: own)) { path in path == executable }.contains(child), true)
        try held.send()
        _ = try await child.waitForExit()
        expectNoDifference(try isListed(), [false, false, false, false, false])
    }

    @Test func keepsAVariableWithAnEqualsSignOrALineBreakWhole() {
        let records = ["A=1=2", "B=x\ny", "C=", "no sign", "A=later"].map { record in Array(record.utf8) }
        expectNoDifference(Environment.variables(records), ["A": "1=2", "B": "x\ny", "C": ""])
    }

    @Test(arguments: [true, false]) func startsAProgramInTheFolderEnvironmentAndSessionItsCallerStates(createSession: Bool) async throws {
        let folder = try TemporaryFolder.current.path
        let (readEnd, writeEnd) = try FileDescriptor.pipe()
        let reader = OwnedFileDescriptor(readEnd)
        let writer = OwnedFileDescriptor(writeEnd)
        let held = try HeldChild(#"echo "$NAME $input" > stated"#, environment: ["NAME": "a=b"], workingDirectory: folder, createSession: createSession)
        defer { await held.finish() }
        #expect((getsid(held.process.pid) == held.process.pid) == createSession)
        try writer.close()
        let pipe = reader.descriptor.chunks()
        let end = await Task.withDeadline(in: .seconds(2)) {
            var chunks = pipe.makeAsyncIterator()
            return await Result { () async throws(Errno) in try await chunks.next(isolation: #isolation) }
        }
        expectNoDifference(end, .success(nil))
        try held.send("from stdin")
        let status = try await held.exit.value()
        expectNoDifference(status, .exited(.exited(0), detail: []))
        expectNoDifference(try String(contentsOf: folder.appending("stated").url, encoding: .utf8), "a=b from stdin\n")
    }

    @Test func leavesOutAProcessThatEndsWhileTheListIsRead() async throws {
        let first = try HeldChild()
        defer { await first.finish() }
        let second = try HeldChild()
        defer { await second.finish() }
        let children = [first, second]
        let program = try first.process.executable()
        let listed = try ProcessInstance.all(in: .user()) { path in
            children.filter { !$0.exit.isResolved }.forEach { child in child.closeAndWait() }
            return path == program
        }
        expectNoDifference(Set(listed.dropFirst()).intersection(children.map(\.process)), [])
    }

    @Test func readsAKernelListWholeThoughItGrew() throws {
        let entries = (0..<200).map(Int32.init)
        let listed = try unsafe listKernel(of: Int32.self) { buffer, size in
            let count = unsafe buffer == nil ? 3 : min(Int(size) / MemoryLayout<Int32>.stride, entries.count)
            unsafe buffer?.initializeMemory(as: Int32.self, from: entries, count: count)
            return Int32(count * MemoryLayout<Int32>.stride)
        }
        expectNoDifference(listed, entries)
    }

    // --- [EXIT]

    @Test func waitsForTheStatusAChildEndsWith() async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        let child = held.process
        let exit = Task.immediate { await Result(catching: child.waitForExit) }
        #expect(!child.hasExited)
        try held.send()
        let ended = await exit.value
        expectNoDifference(ended, .success(.exited(.exited(3), detail: [])))
        #expect(child.hasExited)
    }

    @Test func waitsForTheSignalThatEndsAChildUntilItIsCancelled() async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        let child = held.process
        let (cancelled, exit) = (Task.immediate { await Result(catching: child.waitForExit) }, Task.immediate { await Result(catching: child.waitForExit) })
        cancelled.cancel()
        let abandoned = await cancelled.value
        expectNoDifference(abandoned, .failure(.canceled))
        try child.signal(SIGKILL)
        let ended = await exit.value
        expectNoDifference(ended, .success(.exited(.signaled(SIGKILL), detail: [])))
    }

    @Test func readsTheStatusOfAnotherProcessesChild() async throws {
        let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
        let reader = OwnedFileDescriptor(reading)
        let writer = OwnedFileDescriptor(writing)
        let parent = Configuration(
            executable: .path("/bin/sh"), arguments: ["-c", "/bin/sh -c 'echo $$; read -r _ && exit 3' <&$0 & wait", String(reading.rawValue)],
            platformOptions: .session(shutDownWithin: .zero).spawning(inheriting: [reader.descriptor]))
        let ended = try await parent.lines { lines async throws(ProcessError) in
            var lines = lines.makeAsyncIterator()
            let line = try await lines.next(isolation: #isolation)
            return try await ProcessError.catching {
                let process = try ProcessInstance(of: line.flatMap { line in pid_t(line) } ?? 0)
                let exit = Task.immediate { await Result(catching: process.waitForExit) }
                _ = try writer.descriptor.writeAll("\n".utf8)
                return try await exit.value.get()
            }
        }
        expectNoDifference(ended, .exited(.exited(3), detail: []))
    }

    @Test(arguments: [SIGTERM, SIGINT, SIGHUP, SIGUSR2]) func aSignalItsParentBlocksOrIgnoresEndsAChild(signal: Int32) async throws {
        await #expect(processExitsWith: .success) { [signal] in
            let child = try shieldedFromSignals { try ProcessInstance.spawn(executable: "/bin/sleep", arguments: ["5"]) }
            defer { await withTaskCancellationShield { _ = await child.exit.outcome() } }
            try child.process.signal(signal)
            let ended = await child.exit.outcome()
            expectNoDifference(ended, .success(.exited(.signaled(signal), detail: [])))
        }
    }

    @Test func aChildNobodyCollectedYetHasEnded() async throws {
        let command = Configuration(executable: .path("/bin/sleep"), arguments: ["60"])
        let child = try await command.run(
            input: .none, output: .discarded, error: .discarded, accepting: { _ in true },
            body: { execution async throws(ProcessError) in
                try await ProcessError.catching {
                    let child = try ProcessInstance(of: execution.processIdentifier.value)
                    expectNoDifference(try child.presence(), .living)
                    try execution.send(signal: .kill)
                    _ = try await child.waitForExit()
                    expectNoDifference(try child.presence(), .zombie)
                    let ended = try await child.waitForExit()
                    expectNoDifference(ended, .unobserved(.signaled(SIGKILL)))
                    #expect(child.hasExited)
                    #expect(throws: Errno.noSuchProcess) { try ProcessInstance(of: child.pid) }
                    return child
                }
            }
        ).closureResult
        expectNoDifference(try child.presence(), .gone)
    }

    @Test func aSpawnedChildThatIsGoneStillAnswersHowItEnded() async throws {
        let child = try ProcessInstance.spawn(executable: "/bin/sh", arguments: ["-c", "exit 3"])
        let ended = await child.exit.outcome()
        expectNoDifference(ended, .success(.exited(.exited(3), detail: [])))
        expectNoDifference(try child.process.presence(), .gone)
        let asked = await child.exit.outcome()
        expectNoDifference(asked, ended)
    }

    private static let crashReportCases: [(ProcessExit, Bool?)] = [
        (.exited(.signaled(SIGSEGV), detail: []), true), (.exited(.signaled(SIGABRT), detail: []), true), (.exited(.signaled(SIGXCPU), detail: []), false),
        (.exited(.signaled(SIGXFSZ), detail: []), false), (.exited(.signaled(SIGKILL), detail: []), false), (.exited(.exited(0), detail: [.codeSigning]), true), (.statusWithheld(detail: []), nil),
        (.unobserved(.exited(3)), false), (.unobserved(.signaled(SIGSEGV)), true), (.unobserved(.signaled(SIGTERM)), nil)
    ]

    @Test(arguments: crashReportCases) func expectsACrashReportFromACrashingSignalOrACodeSigningKillAlone(exit: ProcessExit, reports: Bool?) { expectNoDifference(exit.producesReport, reports) }

    // --- [IDENTITY]

    @Test func aReadThatOutlivesItsProcessIsRefused() async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        #expect(throws: Errno.noSuchProcess) { try held.process.read { held.closeAndWait() } }
    }

    @Test(arguments: [("42@123456", ProcessInstance(pid: 42, started: 123_456)), ("0@123", nil), ("42", nil), ("abc@123", nil), ("42@1@2", nil)]) func readsBackItsTextAndRefusesMalformedText(
        text: String, instance: ProcessInstance?
    ) {
        expectNoDifference(ProcessInstance(rawValue: text), instance)
        expectNoDifference(instance.map(\.rawValue) ?? text, text)
    }

    private static let reads: [@Sendable (ProcessInstance) throws -> Void] = [
        { process in _ = try process.executable() }, { process in _ = try process.invocation() }, { process in _ = try process.controllingTerminal() },
        { process in _ = try ResourceUsage(of: process) }, { process in _ = try MainThread(of: process) }, { process in _ = try ProcessInstance.all(in: .children(of: process)) },
        { process in _ = try ProcessInstance.all(in: .group(of: process)) }
    ]

    @Test(arguments: reads.indices) func readsNothingOfTheProcessThatTookOverItsNumber(index: Int) async throws {
        let current = try ProcessInstance.current()
        let earlier = ProcessInstance(pid: current.pid, started: current.started - 1)
        #expect(throws: Never.self) { try Self.reads[index](current) }
        #expect(throws: Errno.noSuchProcess) { try Self.reads[index](earlier) }
        expectNoDifference(try earlier.presence(), .replaced)
        #expect(earlier.hasExited)
        let ended = try await earlier.waitForExit()
        expectNoDifference(ended, .unobserved(nil))
    }

    // --- [MAIN_THREAD]

    @Test(
        arguments: [
            (SSTOP, PROC_FLAG_TRACED, TH_STATE_RUNNING, .traced), (SRUN, PROC_FLAG_TRACED, TH_STATE_STOPPED, .traced), (SRUN, PROC_FLAG_TRACED, TH_STATE_RUNNING, .running),
            (SRUN, PROC_FLAG_PA_SUSP, TH_STATE_STOPPED, .throttled), (SSTOP, PROC_FLAG_PA_THROTTLE, TH_STATE_RUNNING, .stopped)
        ] as [(Int32, Int32, Int32, MainThread.Status)]) func readsTheMainThreadStateWithStopsUnderADebuggerAndStarvationAheadOfTheThreadRunState(
            status: Int32, flags: Int32, run: Int32, state: MainThread.Status
        )
    {
        var process = proc_bsdinfo()
        (process.pbi_status, process.pbi_flags) = (UInt32(status), UInt32(flags))
        var thread = proc_threadinfo()
        thread.pth_run_state = run
        expectNoDifference(MainThread(process, thread, at: SuspendingClock().systemEpoch).state, state)
    }

    @Test(arguments: [(49, MainThread.Status.runnable), (50, .running), (51, .running)]) func runsOnceItRanForHalfOfTheInterval(milliseconds: UInt64, status: MainThread.Status) {
        var process = proc_bsdinfo()
        process.pbi_status = UInt32(SRUN)
        var thread = proc_threadinfo()
        thread.pth_run_state = TH_STATE_RUNNING
        let earlier = MainThread(process, thread, at: SuspendingClock().systemEpoch)
        thread.pth_user_time = milliseconds * NSEC_PER_MSEC
        expectNoDifference(MainThread(process, thread, at: SuspendingClock().systemEpoch.advanced(by: .milliseconds(100))).status(since: earlier), status)
    }
}
