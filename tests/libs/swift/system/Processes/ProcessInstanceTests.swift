internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import Foundation
internal import Subprocess
internal import System
internal import TestSupport
internal import Testing

@testable internal import Processes

// --- [FIXTURES] ------------------------------------------------------------------------

private final class HeldChild: Sendable {
    let process: ProcessInstance
    let exit: Deferred<ProcessExit, Never>
    private let input: OwnedPipe

    init(_ script: String = "exit 3", environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false) throws {
        input = try OwnedPipe()
        (process, exit) = try ProcessInstance.spawn(
            executable: "/bin/sh", arguments: ["-c", "read -r input || exit 1; " + script], environment: environment, workingDirectory: workingDirectory, createSession: createSession,
            input: input.reader)
    }

    func send(_ line: String = "") throws { try input.send("\(line)\n") }

    func closeAndWait() {
        input.close()
        _ = exit.wait()
    }

    func finish() async {
        input.close()
        _ = await exit.wait()
    }
}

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

private func blocking<Value: Sendable, Failure: Error>(_ work: @escaping @Sendable () throws(Failure) -> Value) async -> Result<Value, Failure> {
    let answer = Deferred<Value, Failure>()
    DispatchQueue.global(qos: .utility).async { answer.resolve(with: Result(catching: work)) }
    return await answer.wait()
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct ProcessInstanceTests {
    @Test(arguments: [Errno.permissionDenied, .notPermitted, .ioError]) func exitRegistrationOnlyDropsStatusWhenRefused(failure: Errno) {
        var attempts: [UInt32] = []
        let result = Errno.failure { () throws(Errno) in
            try ProcessExit.registerExit { notes throws(Errno) in
                attempts.append(notes)
                try Errno.require(attempts.count > 1, failure)
            }
        }
        let detail = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
        expectNoDifference(attempts, [detail | UInt32(NOTE_EXITSTATUS)] + (failure == .ioError ? [] : [detail]))
        expectNoDifference(result, failure == .ioError ? .ioError : nil)
    }

    @Test func aWithheldStatusDiffersFromExitZeroAndAnEmptyQueue() throws {
        let detail = NOTE_EXIT | UInt32(NOTE_EXIT_DETAIL)
        expectNoDifference(try ProcessExit.event(received: 1, flags: 0, notes: detail, data: NOTE_EXIT_MEMORY), .statusWithheld(detail: [.memory]))
        expectNoDifference(try ProcessExit.event(received: 1, flags: 0, notes: detail | UInt32(NOTE_EXITSTATUS), data: 0), .exited(.exited(0), detail: []))
        expectNoDifference(try ProcessExit.event(received: 0, flags: 0, notes: detail, data: 0), nil)
        #expect(throws: Errno.ioError) { try ProcessExit.event(received: 1, flags: UInt16(EV_ERROR), notes: 0, data: Errno.ioError.rawValue) }
    }

    // --- [INSPECTION]

    @Test func listsTheListeningTCPPortsAlone() throws {
        let listener = try openSocket(SOCK_STREAM)
        let client = try openSocket(SOCK_STREAM)
        let bound = try openSocket(SOCK_STREAM)
        let datagram = try openSocket(SOCK_DGRAM)
        defer {
            extendLifetime(listener)
            extendLifetime(client)
            extendLifetime(bound)
            extendLifetime(datagram)
        }
        let listening = try bindLoopback(listener.descriptor.rawValue)
        let silent = [try bindLoopback(bound.descriptor.rawValue), try bindLoopback(datagram.descriptor.rawValue)]
        _ = try fileCall { listen(listener.descriptor.rawValue, 1) }
        _ = try fileCall { unsafe withLoopback(port: listening) { address, length in unsafe connect(client.descriptor.rawValue, address, length.pointee) }.value }
        let connected = unsafe withLoopback { address, length in unsafe getsockname(client.descriptor.rawValue, address, length) }.port
        let listed = try ProcessInstance.current().listeningPorts()
        expectNoDifference(Set(listed).intersection(silent + [listening, connected]), [listening])
        expectNoDifference(listed, listed.sorted())
    }

    @Test func sendsOneBinaryDatagramToTheNamedUnixSocket() throws {
        let path = FilePath(_PATH_TMP).appending(UUID().uuidString)
        let receiver = OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { socket(AF_UNIX, SOCK_DGRAM, 0) }))
        defer { extendLifetime(receiver) }
        try unsafe path.withSocketAddress { address, length throws(Errno) in _ = try fileCall { unsafe Darwin.bind(receiver.descriptor.rawValue, address, length) } }
        defer { _ = unsafe path.withPlatformString { path in unsafe unlink(path) } }
        let payload = Data([0, 255, 13, 0, 10])
        try path.sendDatagram(payload)
        var bytes = Data(count: payload.count + 1)
        let count = try fileCall { unsafe bytes.withUnsafeMutableBytes { buffer in unsafe recv(receiver.descriptor.rawValue, buffer.baseAddress, buffer.count, MSG_DONTWAIT) } }
        expectNoDifference(Data(bytes.prefix(count)), payload)
    }

    @Test func aSocketPairNamesThePeerThatCreatedIt() throws {
        var ends: [CInt] = [-1, -1]
        _ = try fileCall { unsafe socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) }
        let near = OwnedFileDescriptor(FileDescriptor(rawValue: ends[0]))
        let far = OwnedFileDescriptor(FileDescriptor(rawValue: ends[1]))
        defer { extendLifetime(far) }
        let peer = try SocketPeer(of: near.descriptor)
        let token: audit_token_t = peer.token
        expectNoDifference(token, try .current())
        expectNoDifference(try audit_token_t(peerOf: near.descriptor), token)
        expectNoDifference(try JSONDecoder().decode(audit_token_t.self, from: JSONEncoder().encode(token)), token)
        expectNoDifference(peer.token.effectiveUID, geteuid())
        expectNoDifference(peer.effectiveProcess, try .current())
        expectNoDifference(peer.effectiveUUID, peer.uuid)
    }

    @Test func excludingEnvironmentPrefixesKeepsOtherKeysAndEmptyValues() {
        let environment: [Environment.Key: String] = ["A": "", "A_X": "1", "B_Y": "2", "a_X": "3"]
        expectNoDifference(environment.excluding(prefixes: ["A_", "B_"]), ["A": "", "a_X": "3"])
        expectNoDifference(environment.excluding(prefixes: []), environment)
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

    @Test(arguments: 5...9) func invocationPreservesEmptyArgumentsAndDistinguishesAMissingEnvironment(length: Int) throws {
        let path = Array(repeating: UInt8(ascii: "p"), count: length)
        let header = withUnsafeBytes(of: Int32(3)) { count in unsafe Array(count) }
        let padding = [UInt8](repeating: 0, count: length < 8 ? 8 - length : 16 - length)
        let fields = header + path + padding + Array("program\0\0last\0".utf8)
        let arguments = ["program", "", "last"]
        expectNoDifference(try ProcessInstance.parseInvocation(from: fields), .init(arguments: arguments, environment: nil))
        expectNoDifference(try ProcessInstance.parseInvocation(from: fields + [0]), .init(arguments: arguments, environment: [:]))
        let area = fields + Array("A=first=value\0B=line\nbreak\0A=other\0C=\0\0".utf8)
        expectNoDifference(try ProcessInstance.parseInvocation(from: area), .init(arguments: arguments, environment: ["A": "first=value", "B": "line\nbreak", "C": ""]))
        #expect(throws: Errno.invalidArgument) { try ProcessInstance.parseInvocation(from: Array(fields.dropLast())) }
        #expect(throws: Errno.invalidArgument) { try ProcessInstance.parseInvocation(from: header + path) }
    }

    @Test func keepsAVariableWithAnEqualsSignOrALineBreakWhole() {
        let records = ["A=1=2", "B=x\ny", "C=", "no sign", "A=later"].map { record in Array(record.utf8) }
        expectNoDifference(Environment.variables(records), ["A": "1=2", "B": "x\ny", "C": ""])
    }

    @Test(arguments: [(501, 501, true), (501, 502, false), (502, 501, false)] as [(uid_t, uid_t, Bool)]) func aUserHoldsTheProcessesOfBothItsCredentials(effective: uid_t, real: uid_t, owned: Bool) {
        var process = proc_bsdinfo()
        (process.pbi_pid, process.pbi_start_tvsec, process.pbi_start_tvusec, process.pbi_uid, process.pbi_ruid) = (42, 2, 3, effective, real)
        var entry = unsafe kinfo_proc()
        unsafe (entry.kp_proc.p_pid, entry.kp_proc.p_starttime) = (42, timeval(tv_sec: 2, tv_usec: 3))
        unsafe (entry.kp_eproc.e_ucred.cr_uid, entry.kp_eproc.e_pcred.p_ruid) = (effective, real)
        let expected = ProcessInstance(pid: 42, started: 2_000_003)
        [ProcessInstance.Record(process), unsafe ProcessInstance.Record(entry)].forEach { record in
            expectNoDifference(record.running(), expected)
            expectNoDifference(record.running(as: 501), owned ? expected : nil)
        }
    }

    @Test(arguments: [(0, SRUN, 0, 0), (42, SZOMB, 0, 0), (42, SRUN, PROC_FLAG_INEXIT, P_WEXIT)] as [(pid_t, Int32, Int32, Int32)]) func aRecordOfAnEndedProcessIsLeftOut(
        pid: pid_t, status: Int32, flags: Int32, entryFlags: Int32
    ) {
        var process = proc_bsdinfo()
        (process.pbi_pid, process.pbi_status, process.pbi_flags) = (UInt32(pid), UInt32(status), UInt32(flags))
        var entry = unsafe kinfo_proc()
        unsafe (entry.kp_proc.p_pid, entry.kp_proc.p_stat, entry.kp_proc.p_flag) = (pid, CChar(status), entryFlags)
        expectNoDifference([ProcessInstance.Record(process), unsafe ProcessInstance.Record(entry)].map { record in record.running() }, [nil, nil])
    }

    // --- [TERMINALS]

    @Test func namesEachDeviceForItsOwnCaller() throws {
        func device(_ terminal: borrowing Terminal) throws -> (name: String?, number: dev_t) {
            let secondary = terminal.secondary
            return (terminal.name.lastComponent?.string, try #require(secondary).stat().specialDeviceID.rawValue)
        }
        let first = try Terminal()
        let second = try Terminal()
        defer {
            extendLifetime(first)
            extendLifetime(second)
        }
        let devices = [try device(first), try device(second), (nil, -1)]
        let reads = Recorded<(expected: String?, actual: String?)>()
        DispatchQueue.concurrentPerform(iterations: 200) { turn in
            let (name, device) = devices[turn % devices.count]
            reads.append((name, ProcessInstance.terminalName(of: device)))
        }
        #expect(reads.elements.allSatisfy { $0.actual == $0.expected })
    }

    @Test func aResizedTerminalOutlivesItsSecondary() throws {
        var terminal = try Terminal(size: .init(rows: 20, columns: 80))
        let larger = Terminal.Size(rows: 33, columns: 121, pixelWidth: 1_200, pixelHeight: 640)
        try terminal.setSize(larger)
        #expect(try terminal.size == larger)
        try (0..<2).forEach { _ in try terminal.closeSecondary() }
        #expect(terminal.secondary == nil)
        #expect(fcntl(terminal.primary.rawValue, F_GETFD) >= 0)
    }

    // --- [ENUMERATION]

    @Test func leavesOutANumberThatLeftTheListWhileItsProcessWasLookedUp() async throws {
        let first = try HeldChild()
        defer { await first.finish() }
        let second = try HeldChild()
        defer { await second.finish() }
        let (a, b) = (first.process, second.process)
        try [[a, b, a], [a, a]].forEach { remaining in
            var lists = [[b.pid, a.pid, b.pid, 0], remaining.map(\.pid)]
            let listed = try ProcessInstance.listed { () throws(Errno) in lists.removeFirst() }
            expectNoDifference(listed, remaining.contains(b) ? [b, a] : [a])
            #expect(lists.isEmpty)
        }
    }

    @Test func listsAChildInEachScopeThatHoldsItUntilItEnds() async throws {
        let folder = try TemporaryFolder.current.path
        let owned = folder.appending("owned")
        try Data().write(to: owned.url)
        let held = try HeldChild("exec 3<owned; echo ready > ready; read -r finished", workingDirectory: folder, createSession: true)
        defer { await held.finish() }
        let (child, own) = (held.process, try ProcessInstance.current())
        try held.send()
        try await TemporaryFolder.waitForFile(at: folder.appending("ready").url)
        let scopes: [ProcessInstance.Scope] = [.children(of: own), .opening(owned)]
        let isListed = { try scopes.map { scope in try ProcessInstance.all(in: scope).contains(child) } }
        expectNoDifference(try isListed(), [true, true])
        expectNoDifference(try ProcessInstance.all(in: .group(of: child)), [child])
        expectNoDifference(try ProcessInstance.all(in: .session(of: child)), [child])
        #expect(try ProcessInstance.all(in: .user(getuid(), matching: .real)).contains(child))
        #expect(try ProcessInstance.all(in: .user(geteuid(), matching: .effective)).contains(child))
        expectNoDifference(try ProcessInstance.all(in: .system).contains(child), geteuid() == 0)
        #expect(try ProcessInstance.all(in: .children(of: child)).isEmpty)
        let executable = try child.executable()
        expectNoDifference(try ProcessInstance.processName(of: child.pid), executable.lastComponent?.string)
        let name = try #require(try child.name())
        expectNoDifference(try ProcessInstance.matching(name: name, in: .group(of: child)), [child])
        expectNoDifference(try ProcessInstance.matching(name: name + "!", in: .group(of: child)), [])
        expectNoDifference(try ProcessInstance.all(in: .children(of: own)) { path in path == executable }.contains(child), true)
        try held.send()
        _ = try await child.waitForExit()
        _ = await held.exit.wait()
        expectNoDifference(try isListed(), [false, false])
        #expect(throws: Errno.noSuchProcess) { try ProcessInstance.all(in: .group(of: child)) }
        #expect(throws: Errno.noSuchProcess) { try ProcessInstance.all(in: .session(of: child)) }
    }

    @Test func leavesOutAProcessThatEndsWhileTheListIsRead() async throws {
        let first = try HeldChild()
        defer { await first.finish() }
        let second = try HeldChild()
        defer { await second.finish() }
        let children = [first, second]
        let own = try ProcessInstance.current()
        let listed = await blocking { () throws(Errno) in
            try ProcessInstance.all(in: .children(of: own)) { _ in
                children.forEach { child in child.closeAndWait() }
                return true
            }
        }
        expectNoDifference(Set(try listed.get()).intersection(children.map(\.process)), [])
    }

    @Test func readsAKernelListWholeThoughItGrew() throws {
        let entries = (0..<200).map(Int32.init)
        let listed = try unsafe listKernel(of: Int32.self) { buffer, size in
            let count = unsafe buffer == nil ? 3 : min(Int(size) / MemoryLayout<Int32>.stride, entries.count)
            unsafe buffer?.initialize(from: entries, count: count)
            return Int32(count * MemoryLayout<Int32>.stride)
        }
        expectNoDifference(listed, entries)
    }

    @Test func aKernelListRefusesAPartialRecordAndASizeItCannotAskFor() throws {
        #expect(throws: Errno.permissionDenied) { try unsafe listKernel(of: Int32.self) { _, _ throws(Errno) in throw .permissionDenied } }
        #expect(throws: Errno.ioError) { try unsafe listKernel(of: Int32.self, capacity: 2) { _, _ in 3 } }
        #expect(throws: Errno.overflow) { try unsafe listKernel(of: Int32.self) { _, _ in .max } }
        #expect(throws: Errno.overflow) { try unsafe listKernel(of: UInt64.self, capacity: .max) { _, _ in 0 } }
    }

    @Test(arguments: [(true, .success(0)), (false, .failure(.permissionDenied))] as [(Bool, Result<Int32, Errno>)]) func anEmptyAnswerIsAFailureOnlyWhereOneIsUnexpected(
        allowed: Bool, expected: Result<Int32, Errno>
    ) {
        let read = Result { () throws(Errno) in
            try processByteCount(allowingEmpty: allowed) {
                errno = EACCES
                return 0
            }
        }
        expectNoDifference(read, expected)
    }

    // --- [LIFECYCLE]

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

    @Test func waitsForTheStatusAChildEndsWith() async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        let child = held.process
        let exit = Task.immediate { await Result(catching: child.waitForExit) }
        #expect(!child.hasExited)
        try held.send()
        let (ended, collected) = await (exit.value, held.exit.wait())
        expectNoDifference(ended, .success(.exited(.exited(3), detail: [])))
        expectNoDifference(collected, .success(.exited(.exited(3), detail: [])))
        #expect(child.hasExited)
        let late = try await child.waitForExit()
        expectNoDifference(late, .unobserved(nil))
    }

    @Test(arguments: [false, true]) func cancellingOneObserverPreservesTheStatusForItsPeerAndOwner(signalled: Bool) async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        let child = held.process
        let (cancelled, exit) = (Task.immediate { await Result(catching: child.waitForExit) }, Task.immediate { await Result(catching: child.waitForExit) })
        defer {
            exit.cancel()
            _ = await exit.value
        }
        cancelled.cancel()
        let abandoned = await cancelled.value
        expectNoDifference(abandoned, .failure(.canceled))
        try signalled ? child.signal(.kill) : held.send()
        let ended = await exit.value
        let expected = ProcessExit.exited(signalled ? .signaled(SIGKILL) : .exited(3), detail: [])
        expectNoDifference(ended, .success(expected))
        #expect(await held.exit.wait() == .success(expected))
    }

    @Test func readsTheStatusOfAnotherProcessesChild() async throws {
        let hold = try OwnedPipe()
        defer { hold.close() }
        let parent = shell(#""$BASH" -c 'echo $$; read -r _ && exit 3' <&$0 & wait"#, inheriting: [hold.reader])
        let ended = try await parent.lines { lines async throws(ProcessError) in
            var lines = lines.makeAsyncIterator()
            let line = try await lines.next(isolation: #isolation)
            return try await ProcessError.catching {
                let process = try ProcessInstance(of: line.flatMap { line in pid_t(line) } ?? 0)
                let exit = Task.immediate { await Result(catching: process.waitForExit) }
                try hold.send("\n")
                return try await exit.value.get()
            }
        }
        expectNoDifference(ended, .exited(.exited(3), detail: []))
    }

    @Test(arguments: [SIGTERM, SIGINT, SIGHUP, SIGUSR2]) func aSignalItsParentBlocksOrIgnoresEndsAChild(signal: Int32) async throws {
        await #expect(processExitsWith: .success) { [signal] in
            let child = try shieldedFromSignals { try HeldChild() }
            defer { await child.finish() }
            try child.process.signal(Signal(rawValue: signal))
            let ended = await child.exit.outcome()
            expectNoDifference(ended, .success(.exited(.signaled(signal), detail: [])))
        }
    }

    @Test func aChildNobodyCollectedYetHasEnded() async throws {
        let command = shell("read -r hold", options: PlatformOptions())
        let child = try await command.run(
            input: .inputWriter, output: .discarded, error: .discarded, accepting: { _ in true },
            body: { execution async throws(ProcessError) in
                try await ProcessError.catching {
                    let child = try ProcessInstance(of: execution.processIdentifier.value)
                    expectNoDifference(try child.presence(), .running)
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
        expectNoDifference(try child.presence(), .absent)
    }

    @Test func aSpawnedChildThatIsGoneStillAnswersHowItEnded() async throws {
        let child = try ProcessInstance.spawn(executable: "/bin/sh", arguments: ["-c", "exit 3"])
        let ended = await child.exit.wait()
        expectNoDifference(ended, .success(.exited(.exited(3), detail: [])))
        expectNoDifference(try child.process.presence(), .absent)
        let asked = await child.exit.wait()
        expectNoDifference(asked, ended)
    }

    private static let crashReportCases: [(ProcessExit, Bool?)] = [
        (.exited(.signaled(SIGSEGV), detail: []), true), (.exited(.signaled(SIGABRT), detail: []), true), (.exited(.signaled(SIGXCPU), detail: []), false),
        (.exited(.signaled(SIGXFSZ), detail: []), false), (.exited(.signaled(SIGKILL), detail: []), false), (.exited(.exited(0), detail: [.codeSigning]), true), (.statusWithheld(detail: []), nil),
        (.unobserved(.exited(3)), false), (.unobserved(.signaled(SIGSEGV)), true), (.unobserved(.signaled(SIGTERM)), nil)
    ]

    @Test(arguments: crashReportCases) func expectsACrashReportFromACrashingSignalOrACodeSigningKillAlone(exit: ProcessExit, reports: Bool?) { expectNoDifference(exit.producesReport, reports) }

    // --- [IDENTITY]

    @Test(arguments: [false, true]) func aReadThatOutlivesItsProcessIsRefusedWhateverItAnswered(fails: Bool) async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        let read = await blocking { () throws(ProcessError) in
            try held.process.read(mapping: ProcessError.system) { () throws(ProcessError) in
                held.closeAndWait()
                try ProcessError.require(!fails, .mach(MachStatus(KERN_INVALID_ARGUMENT)))
                return 7
            }
        }
        expectNoDifference(read[case: \.failure]?[case: \.system], .noSuchProcess)
    }

    @Test func aFailedReadOfALivingProcessKeepsItsFailure() throws {
        let failure = #expect(throws: ProcessError.self) {
            try ProcessInstance.current().read(mapping: ProcessError.system) { () throws(ProcessError) in throw .mach(MachStatus(KERN_INVALID_ARGUMENT)) }
        }
        expectNoDifference(failure?[case: \.mach]?.code, KERN_INVALID_ARGUMENT)
    }

    @Test(arguments: [(SRUN, 7, .success(1)), (SZOMB, 7, .failure(.noSuchProcess)), (SRUN, 8, .failure(.noSuchProcess))] as [(Int32, UInt64, Result<Int, Errno>)])
    func aSampleOfAZombieOrOfTheNextOwnerOfTheNumberIsRefused(status: Int32, started: UInt64, expected: Result<Int, Errno>) {
        var record = proc_bsdinfo()
        (record.pbi_pid, record.pbi_status, record.pbi_start_tvusec) = (42, UInt32(status), started)
        let sampled = Result { () throws(Errno) in try ProcessInstance(pid: 42, started: 7).sample { (1, record) } }
        expectNoDifference(sampled, expected)
    }

    @Test(
        arguments: [
            ("42@123456", ProcessInstance(pid: 42, started: 123_456)), ("42@0", .init(pid: 42, started: 0)), ("42@18446744073709551615", .init(pid: 42, started: .max)), ("0@123", nil), ("42", nil),
            ("abc@123", nil), ("42@1@2", nil), ("+42@1", nil), ("-42@1", nil), ("42@01", nil), ("42@18446744073709551616", nil)
        ] as [(String, ProcessInstance?)]) func readsBackItsTextAndRefusesMalformedText(text: String, instance: ProcessInstance?)
    {
        expectNoDifference(ProcessInstance(rawValue: text), instance)
        expectNoDifference(instance.map(\.rawValue) ?? text, text)
    }

    private static let reads: [@Sendable (ProcessInstance) throws -> Void] = [
        { process in _ = try process.executable() }, { process in _ = try process.invocation() }, { process in _ = try process.controllingTerminal() },
        { process in _ = try ResourceUsage(of: process) }, { process in _ = try MainThread(of: process) }, { process in _ = try ProcessInstance.all(in: .children(of: process)) },
        { process in _ = try ProcessInstance.all(in: .group(of: process)) }
    ]

    @Test(arguments: reads.indices) func readsNothingOfTheProcessThatTookOverItsNumber(index: Int) async throws {
        let held = try HeldChild(createSession: true)
        defer { await held.finish() }
        let current = held.process
        let earlier = ProcessInstance(pid: current.pid, started: current.started - 1)
        #expect(throws: Never.self) { try Self.reads[index](current) }
        #expect(throws: Errno.noSuchProcess) { try Self.reads[index](earlier) }
        expectNoDifference(try earlier.presence(), .replaced)
        #expect(earlier.hasExited)
        let ended = try await earlier.waitForExit()
        expectNoDifference(ended, .unobserved(nil))
    }

    @Test func anAuditTokenEndsWithTheProgramItNamesWhileItsProcessGoesOn() async throws {
        let folder = try TemporaryFolder.current.path
        let held = try HeldChild("exec /bin/sh -c 'echo ready > ready; read -r finished'", workingDirectory: folder)
        defer { await held.finish() }
        let received = try held.process.auditToken()
        expectNoDifference(try ProcessInstance(received), held.process)
        try held.send()
        try await TemporaryFolder.waitForFile(at: folder.appending("ready").url)
        let current = try held.process.auditToken()
        expectNoDifference(current.pid, received.pid)
        #expect(current != received)
        expectNoDifference(try ProcessInstance(current), held.process)
        #expect(throws: Errno.noSuchProcess) { try received.executable() }
        #expect(throws: Errno.noSuchProcess) { try ProcessInstance(received) }
    }

    @Test func aRequestedSignalTargetsOnlyTheSelectedChild() async throws {
        let held = try HeldChild()
        defer { await held.finish() }
        expectNoDifference(try held.process.requestTermination(.signal(.suspend)), .suspend)
        expectNoDifference(try held.process.requestTermination(.signal(.resume)), .resume)
        expectNoDifference(try held.process.requestTermination(.force), .kill)
        _ = await held.exit.wait()
        let failure = #expect(throws: ProcessError.self) { try held.process.requestTermination(.force) }
        expectNoDifference(failure?[case: \.system], .noSuchProcess)
    }

    @Test func onlyAChildMovesToTheBackground() async throws {
        let started = try TemporaryFolder.current.path.appending("started")
        let held = try HeldChild("/bin/sh -c 'echo $$ > number; mv number started; read -r finished'; exit 0", workingDirectory: TemporaryFolder.current.path)
        defer { await held.finish() }
        try held.send()
        try await TemporaryFolder.waitForFile(at: started.url)
        let number = try String(contentsOf: started.url, encoding: .utf8).split(whereSeparator: \.isNewline).first
        let grandchild = try ProcessInstance(of: #require(number.flatMap { text in pid_t(text) }))
        let stale = ProcessInstance(pid: held.process.pid, started: held.process.started - 1)
        #expect(throws: Errno.noSuchProcess) { try stale.setBackground(true) }
        #expect(try !held.process.background().byOthers)
        try held.process.setBackground(true)
        expectNoDifference(try held.process.background(), .init(byProcess: false, byOthers: true))
        #expect(throws: Errno.notPermitted) { try grandchild.setBackground(true) }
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

    @Test(
        arguments: [(43, MainThread.Identity.handle(11), 100, 3), (42, .handle(12), 100, 3), (42, .id(11), 100, 3), (42, .handle(11), 0, 3), (42, .handle(11), 100, 1)]
            as [(UInt32, MainThread.Identity, Int, UInt64)]) func aReadingWithNothingToCompareKeepsItsOwnState(pid: UInt32, identity: MainThread.Identity, elapsed: Int, ran: UInt64)
    {
        func thread(of pid: UInt32, identity: MainThread.Identity, after elapsed: Int = 0, ran: UInt64) -> MainThread {
            var (process, thread) = (proc_bsdinfo(), proc_threadinfo())
            (process.pbi_pid, process.pbi_status) = (pid, UInt32(SRUN))
            (thread.pth_run_state, thread.pth_user_time) = (TH_STATE_RUNNING, ran * NSEC_PER_MSEC)
            return MainThread(process, thread, at: SuspendingClock().systemEpoch.advanced(by: .milliseconds(elapsed)), identity: identity)
        }
        expectNoDifference(thread(of: pid, identity: identity, after: elapsed, ran: ran).status(since: thread(of: 42, identity: .handle(11), ran: 2)), .running)
    }
}
