internal import CustomDump
internal import Darwin
internal import Foundation
internal import Subprocess
internal import System
internal import Testing

@testable internal import Processes

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct ProcessInstanceTests {
    private static func makeSocket(kind: Int32, state: Int32, port: UInt16) -> socket_fdinfo {
        var info = socket_fdinfo()
        info.psi.soi_kind = kind
        unsafe info.psi.soi_proto.pri_tcp.tcpsi_state = state
        unsafe info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport = Int32(port.bigEndian)
        return info
    }

    @Test
    func parsesListeningTCPPortsSortedAndDeduplicated() {
        let sockets: [socket_fdinfo] = [
            Self.makeSocket(kind: Int32(SOCKINFO_TCP), state: TSI_S_LISTEN, port: 8443),
            Self.makeSocket(kind: Int32(SOCKINFO_TCP), state: TSI_S_ESTABLISHED, port: 9000),
            Self.makeSocket(kind: Int32(SOCKINFO_IN), state: TSI_S_LISTEN, port: 53),
            Self.makeSocket(kind: Int32(SOCKINFO_TCP), state: TSI_S_LISTEN, port: 8080),
            Self.makeSocket(kind: Int32(SOCKINFO_TCP), state: TSI_S_LISTEN, port: 8443),
        ]
        expectNoDifference(ProcessInstance.parseListeningPorts(from: sockets), [8080, 8443])
    }

    @Test
    func parsesArgumentsAndEnvironmentFromKernelProcsArgsBuffer() throws {
        var bytes = Data()
        let argc = Int32(2)
        withUnsafeBytes(of: argc) { buffer in unsafe bytes.append(contentsOf: buffer) }
        let executable = Array("/usr/bin/env\0".utf8)
        bytes.append(contentsOf: executable)
        let alignedPadding = MemoryLayout<user_addr_t>.size - (executable.count % MemoryLayout<user_addr_t>.size)
        bytes.append(contentsOf: [UInt8](repeating: 0, count: alignedPadding))
        bytes.append(contentsOf: "/usr/bin/env\0-i\0FOO=bar\0EMPTY=\0\0".utf8)
        let invocation = try ProcessInstance.parseInvocation(from: Array(bytes))
        expectNoDifference(invocation.arguments, ["/usr/bin/env", "-i"])
        let fooKey = try #require(Environment.Key(rawValue: "FOO"))
        let emptyKey = try #require(Environment.Key(rawValue: "EMPTY"))
        expectNoDifference(
            invocation.environment,
            [
                fooKey: "bar",
                emptyKey: "",
            ],
        )
    }

    @Test(
        arguments: [
            (SSTOP, PROC_FLAG_TRACED, TH_STATE_RUNNING, .traced),
            (SRUN, PROC_FLAG_TRACED, TH_STATE_STOPPED, .traced),
            (SRUN, PROC_FLAG_TRACED, TH_STATE_RUNNING, .running),
            (SRUN, PROC_FLAG_PA_SUSP, TH_STATE_STOPPED, .throttled),
            (SSTOP, PROC_FLAG_PA_THROTTLE, TH_STATE_RUNNING, .stopped),
        ] as [(Int32, Int32, Int32, MainThread.Status)]
    )
    func readsTheMainThreadStateWithStopsUnderADebuggerAndStarvationAheadOfTheThreadRunState(
        status: Int32,
        flags: Int32,
        run: Int32,
        state: MainThread.Status,
    ) {
        var process = proc_bsdinfo()
        (process.pbi_status, process.pbi_flags) = (UInt32(status), UInt32(flags))
        var thread = proc_threadinfo()
        thread.pth_run_state = run
        let instant = SuspendingClock().systemEpoch
        expectNoDifference(MainThread(process, thread, at: instant).state, state)
    }

    @Test
    func computesMainThreadStatusTransitionsFromElapsedTime() {
        let t0 = SuspendingClock().systemEpoch
        let t1 = t0.advanced(by: .milliseconds(100))
        var runningProcess = proc_bsdinfo()
        runningProcess.pbi_status = UInt32(SRUN)
        var earlierThread = proc_threadinfo()
        earlierThread.pth_run_state = TH_STATE_RUNNING
        earlierThread.pth_user_time = 10_000_000
        let earlier = MainThread(runningProcess, earlierThread, at: t0)

        var throttledLater = earlierThread
        throttledLater.pth_user_time = 20_000_000
        expectNoDifference(MainThread(runningProcess, throttledLater, at: t1).status(since: earlier), .runnable)

        var activeLater = earlierThread
        activeLater.pth_user_time = 80_000_000
        expectNoDifference(MainThread(runningProcess, activeLater, at: t1).status(since: earlier), .running)
    }

    @Test
    func roundTripsRawValueAndRejectsMalformedStrings() {
        let valid = ProcessInstance(rawValue: "42@123456")
        expectNoDifference(valid, ProcessInstance(pid: 42, started: 123_456))
        expectNoDifference(valid?.rawValue, "42@123456")
        for malformed in ["0@123", "42", "abc@123"] {
            expectNoDifference(ProcessInstance(rawValue: malformed), nil)
        }
    }

    @Test
    func queriesTypedKernelInformationForTheCurrentProcess() throws {
        let instance = try ProcessInstance.current()
        let record = try information(of: instance.pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self)
        expectNoDifference(record.pbsi_pid, UInt32(getpid()))
    }

    private static let crashReportCases: [(ProcessExit, Bool?)] = [
        (.exited(.signaled(SIGSEGV), detail: []), true),
        (.exited(.signaled(SIGABRT), detail: []), true),
        (.exited(.signaled(SIGXCPU), detail: []), false),
        (.exited(.signaled(SIGXFSZ), detail: []), false),
        (.exited(.signaled(SIGKILL), detail: []), false),
        (.exited(.exited(0), detail: [.codeSigning]), true),
        (.statusWithheld(detail: []), nil),
        (.unobserved(.exited(3)), false),
        (.unobserved(.signaled(SIGSEGV)), true),
        (.unobserved(.signaled(SIGTERM)), nil),
    ]

    @Test(arguments: crashReportCases)
    func expectsACrashReportFromACrashingSignalOrACodeSigningKillAlone(exit: ProcessExit, reports: Bool?) {
        expectNoDifference(exit.producesReport, reports)
    }
}
