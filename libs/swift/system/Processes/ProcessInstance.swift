public import Darwin
internal import Dispatch
internal import Encoding
internal import Foundation
internal import MachO.dyld.utils
public import Subprocess
internal import Synchronization
public import System

// --- [STATE] ---------------------------------------------------------------------------

private let pendingReapers = Mutex<[ObjectIdentifier: any DispatchSourceProcess]>([:])

// --- [MODELS] --------------------------------------------------------------------------

public struct ProcessInstance: Codable, Hashable, Sendable {
    public struct SpawnOptions: Equatable, Sendable {
        public var environment: [String: String]?
        public var workingDirectory: FilePath?
        public var createSession: Bool
        public var discardStandardIO: Bool

        public init(environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false, discardStandardIO: Bool = true) {
            self.environment = environment
            self.workingDirectory = workingDirectory
            self.createSession = createSession
            self.discardStandardIO = discardStandardIO
        }
    }

    public struct Invocation: Equatable, Sendable {
        public let arguments: [String]
        public let environment: [Environment.Key: String]?
    }

    public struct BackgroundRequest: Equatable, Sendable {
        public let byProcess: Bool
        public let byOthers: Bool
    }

    public enum BackgroundPriority: Sendable {
        case normal
        case background
    }

    public let pid: pid_t
    public let started: UInt64
}

extension ProcessInstance: RawRepresentable, CustomStringConvertible {
    public var rawValue: String { "\(pid)@\(started)" }
    public var description: String { rawValue }

    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "@", omittingEmptySubsequences: false)
        switch (parts.first.flatMap { pid_t($0) }, parts.dropFirst().first.flatMap { UInt64($0) }, parts.count) {
        case (let pid?, let started?, 2) where pid > 0: self.init(pid: pid, started: started)
        default: return nil
        }
    }
}

extension ProcessInstance {
    // --- [IDENTITY]

    public init(of pid: pid_t) throws(Errno) { try unsafe self.init(Self.entry(of: pid)) }

    init(_ entry: kinfo_proc) {
        let start: timeval = unsafe entry.kp_proc.p_starttime
        unsafe self.init(pid: entry.kp_proc.p_pid, started: UInt64(start.tv_sec) * USEC_PER_SEC + UInt64(start.tv_usec))
    }

    init(_ process: proc_bsdinfo) { self.init(pid: pid_t(bitPattern: process.pbi_pid), started: process.pbi_start_tvsec * USEC_PER_SEC + process.pbi_start_tvusec) }

    public enum Presence: Equatable, Sendable {
        case living
        case zombie
        case gone
        case replaced
    }

    public func presence() throws(Errno) -> Presence {
        do throws(Errno) {
            let record = try unsafe Self.entry(of: pid, includingZombie: true)
            return switch (unsafe Self(record), unsafe Int32(record.kp_proc.p_stat)) {
            case (self, SZOMB): .zombie
            case (self, _): .living
            default: .replaced
            }
        } catch  where error == .noSuchProcess { return .gone }
    }

    public var hasExited: Bool { exitPresence != nil }

    private var exitPresence: Presence? {
        switch Result(catching: { () throws(Errno) in try presence() }) {
        case .success(.zombie): .zombie
        case .success(.gone): .gone
        case .success(.replaced): .replaced
        case .success(.living), .failure: nil
        }
    }

    private func requireLive() throws(Errno) {
        let outcome: Result<Void, Errno> =
            switch try presence() {
            case .living: .success(())
            case .zombie, .gone, .replaced: .failure(.noSuchProcess)
            }
        try outcome.get()
    }

    package func read<Value, Failure: Error>(exited: Failure, _ body: () throws(Failure) -> Value) throws(Failure) -> Value { try read(classifyingIdentityFailure: { _ in exited }, body) }

    package func read<Value, Failure: Error>(classifyingIdentityFailure classify: (Errno) -> Failure, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        do throws(Errno) { try requireLive() } catch { throw classify(error) }
        let outcome = Result(catching: body)
        do throws(Errno) { try requireLive() } catch { throw classify(error) }
        return try outcome.get()
    }

    func read<Value>(_ body: () throws(Errno) -> Value) throws(Errno) -> Value { try read(classifyingIdentityFailure: { $0 }, body) }

    public static func current() throws(ProcessError) -> Self { try ProcessError.catching(as: ProcessError.Reason.system) { () throws(Errno) in try Self(of: getpid()) } }

    public static func name(of pid: pid_t) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: MemoryLayout.size(ofValue: proc_bsdinfo().pbi_name)) { name in
            unsafe name.initialize(repeating: 0)
            let length = unsafe proc_name(pid, name.baseAddress, UInt32(name.count))
            return switch Int(length) {
            case 1...name.count: unsafe String(decoding: UnsafeRawBufferPointer(start: name.baseAddress, count: Int(length)), as: UTF8.self)
            default: nil
            }
        }
    }

    // --- [SPAWNING]

    @discardableResult public static func spawn(executable: FilePath, options: SpawnOptions, arguments: [String] = []) throws(ProcessError) -> Self {
        try ProcessError.catching(as: ProcessError.Reason.system) { () throws(Errno) in try spawnPOSIX(executable: executable, arguments: arguments, options: options) }
    }

    @discardableResult public static func spawn(
        executable: FilePath, arguments: [String] = [], environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false
    ) throws(ProcessError) -> Self {
        try spawn(executable: executable, options: SpawnOptions(environment: environment, workingDirectory: workingDirectory, createSession: createSession), arguments: arguments)
    }

    private static func spawnPOSIX(executable: FilePath, arguments: [String], options: SpawnOptions) throws(Errno) -> Self {
        var attributes: posix_spawnattr_t?
        try checkPOSIX(unsafe posix_spawnattr_init(&attributes))
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) | (options.createSession ? Int16(POSIX_SPAWN_SETSID) : 0)
        try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, flags))

        var actions: posix_spawn_file_actions_t?
        try checkPOSIX(unsafe posix_spawn_file_actions_init(&actions))
        defer { _ = unsafe posix_spawn_file_actions_destroy(&actions) }

        switch options.discardStandardIO ? "/dev/null" : nil {
        case let nullPath?:
            try checkPOSIX(unsafe posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, nullPath, O_RDONLY, 0))
            try checkPOSIX(unsafe posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, nullPath, O_WRONLY, 0))
            try checkPOSIX(unsafe posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, nullPath, O_WRONLY, 0))
        case nil: ()
        }
        switch options.workingDirectory {
        case let directory?: try checkPOSIX(unsafe directory.withPlatformString { path in unsafe posix_spawn_file_actions_addchdir(&actions, path) })
        case nil: ()
        }

        var childPID: pid_t = 0
        try unsafe withCStringArray([executable.string] + arguments) { argv throws(Errno) in
            switch options.environment {
            case let custom?:
                let pairs = custom.map { key, value in "\(key)=\(value)" }
                try unsafe withCStringArray(pairs) { envp throws(Errno) in
                    try checkPOSIX(unsafe executable.withPlatformString { path in unsafe posix_spawn(&childPID, path, &actions, &attributes, argv, envp) })
                }
            case nil: try checkPOSIX(unsafe executable.withPlatformString { path in unsafe posix_spawn(&childPID, path, &actions, &attributes, argv, environ) })
            }
        }
        let instance = try unsafe Self(entry(of: childPID, includingZombie: true))
        reapOnExit(pid: childPID)
        return instance
    }

    private static func reapOnExit(pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        let key = ObjectIdentifier(source)
        let reap: @Sendable () -> Void = { [weak source] in
            var status: Int32 = 0
            let outcome = sequence(state: ()) { _ -> (pid_t, Int32)? in
                errno = 0
                let waited = unsafe waitpid(pid, &status, WNOHANG)
                return (waited, errno)
            }.first { waited, code in waited != -1 || code != EINTR }
            switch outcome {
            case .some((pid, _)), .some((-1, ECHILD)): source?.cancel()
            default: ()
            }
        }
        source.setRegistrationHandler(handler: reap)
        source.setEventHandler(handler: reap)
        source.setCancelHandler { _ = pendingReapers.withLock { held in held.removeValue(forKey: key) } }
        pendingReapers.withLock { held in held[key] = source }
        source.activate()
    }

    private static func checkPOSIX(_ status: Int32) throws(Errno) {
        let outcome: Result<Void, Errno> = status == 0 ? .success(()) : .failure(Errno(rawValue: status))
        try outcome.get()
    }

    private static func withCStringArray<Value>(_ strings: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) -> Value) throws(Errno) -> Value {
        var pointers: [UnsafeMutablePointer<CChar>?] = unsafe strings.map { string in unsafe strdup(string) }
        defer { unsafe pointers.forEach { pointer in unsafe free(pointer) } }
        let allocation: Result<Void, Errno> = unsafe pointers.contains { pointer in unsafe pointer == nil } ? .failure(.noMemory) : .success(())
        try allocation.get()
        unsafe pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { buffer throws(Errno) in
            switch buffer.baseAddress {
            case let base?: try unsafe body(base)
            case nil: throw .noMemory
            }
        }
    }

    // --- [QUERIES]

    private static func entry(of pid: pid_t, includingZombie: Bool = false) throws(Errno) -> kinfo_proc {
        let valid: Result<Void, Errno> = pid > 0 ? .success(()) : .failure(.noSuchProcess)
        try valid.get()
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = unsafe kinfo_proc()
        let capacity = unsafe MemoryLayout<kinfo_proc>.stride
        var size = capacity
        let status = unsafe sysctl(&name, u_int(name.count), &entry, &size, nil, 0)
        return switch (status, size) {
        case (0, 0): throw .noSuchProcess
        case (0, capacity):
            switch unsafe Int32(entry.kp_proc.p_stat) {
            case SZOMB where !includingZombie: throw .noSuchProcess
            default: unsafe entry
            }
        case (0, _): throw .ioError
        default: throw Errno(rawValue: errno)
        }
    }

    private static func pids(_ filter: Int32 = PROC_ALL_PIDS, of id: UInt32 = 0) throws(Errno) -> [pid_t] {
        try unsafe listKernel(of: pid_t.self) { buffer, size in unsafe proc_listpids(UInt32(filter), id, buffer, size) }
    }

    static func instances(_ filter: Int32, of id: UInt32, where member: (kinfo_proc) -> Bool) throws(Errno) -> [Self] {
        try pids(filter, of: id).map { (pid: pid_t) throws(Errno) -> Self? in
            do throws(Errno) {
                let row: kinfo_proc = try unsafe entry(of: pid)
                return unsafe member(row) ? Self(row) : nil
            } catch  where error == .noSuchProcess { return nil }
        }.compactMap(\.self)
    }

    public static func currentUser() throws(Errno) -> [Self] {
        let (effective, real): (uid_t, uid_t) = (geteuid(), getuid())
        return try unsafe instances(PROC_UID_ONLY, of: effective) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_ucred.cr_uid == effective && row.kp_eproc.e_pcred.p_ruid == real }
    }

    public static func all(executing matching: (FilePath) -> Bool) throws(Errno) -> [Self] {
        try pids().map { (pid: pid_t) throws(Errno) -> Self? in
            do throws(Errno) {
                let instance = try Self(of: pid)
                return matching(try instance.executable()) ? instance : nil
            } catch  where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) { return nil }
        }.compactMap(\.self)
    }

    public func executable() throws(Errno) -> FilePath { try read { () throws(Errno) -> FilePath in try unsafe Self.executable { path, capacity in unsafe proc_pidpath(pid, path, capacity) } } }

    public static func executable(of token: audit_token_t) throws(Errno) -> FilePath {
        var token = token
        return try unsafe executable { path, capacity in unsafe proc_pidpath_audittoken(&token, path, capacity) }
    }

    private static func executable(_ query: (UnsafeMutablePointer<CChar>, UInt32) -> Int32) throws(Errno) -> FilePath {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(PROC_PIDPATHINFO_SIZE)) { path throws(Errno) in
            switch path.baseAddress {
            case nil: throw .ioError
            case let base?:
                unsafe path.initialize(repeating: 0)
                errno = 0
                let length = Int(unsafe query(base, UInt32(path.count)))
                return switch (length, errno) {
                case (1..<path.count, _) where unsafe path[length] == 0: unsafe FilePath(platformString: base)
                case (0, let code) where code != 0: throw Errno(rawValue: code)
                case (0, _): throw .noSuchFileOrDirectory
                default: throw .ioError
                }
            }
        }
    }

    // --- [EXECUTION]

    public func invocation() throws(Errno) -> Invocation { try read { () throws(Errno) in try Self.parseInvocation(from: Self.argumentArea(of: pid)) } }

    private static func argumentArea(of pid: pid_t) throws(Errno) -> [UInt8] {
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let limit = sysconf(_SC_ARG_MAX)
        let capacity =
            switch limit {
            case 1...: limit + Int(getpagesize()) + MemoryLayout<Int32>.size
            default: throw Errno(rawValue: errno)
            }
        var size = capacity
        var failure: Errno?
        let area = unsafe [UInt8](unsafeUninitializedCapacity: capacity) { buffer, written in
            let status = unsafe sysctl(&name, u_int(name.count), buffer.baseAddress, &size, nil, 0)
            failure = status == 0 ? (size <= buffer.count ? nil : .ioError) : Errno(rawValue: errno)
            written = failure == nil ? size : 0
        }
        return switch failure {
        case nil: area
        case let failure?: throw failure
        }
    }

    static func parseInvocation(from area: [UInt8]) throws(Errno) -> Invocation {
        let header = MemoryLayout<Int32>.size
        let alignment = MemoryLayout<user_addr_t>.size
        let argumentCount = area.count >= header ? Int(area.span.bytes.load(fromByteOffset: 0, as: Int32.self)) : -1
        let payload = area.dropFirst(header)
        switch (argumentCount, payload.firstIndex(of: 0)) {
        case (let count, let end?) where count >= 0 && end > payload.startIndex && area.last == 0:
            let pathLength = end - payload.startIndex
            let start = payload.startIndex + (pathLength / alignment + 1) * alignment
            let strings = payload.dropFirst(start - payload.startIndex).split(separator: 0, omittingEmptySubsequences: false).dropLast()
            let alignedZeroes = start <= payload.endIndex && payload[end..<min(start, payload.endIndex)].allSatisfy { $0 == 0 }
            switch strings.count {
            case count... where alignedZeroes:
                let variables = strings.dropFirst(count)
                let apple = variables.indices.first { index in
                    let field = variables[index]
                    let aligned = (field.startIndex - payload.startIndex).isMultiple(of: alignment)
                    return aligned && field.starts(with: "pfz=0x".utf8) && variables[variables.index(after: index)...].prefix(2).contains { $0.starts(with: "stack_guard=".utf8) }
                }
                let padding = variables.lastIndex { !$0.isEmpty }.map(variables.index(after:)) ?? variables.startIndex
                let environment = (apple ?? (padding < variables.endIndex ? padding : nil)).map { end in Environment.variables(variables[..<end]) }
                return Invocation(arguments: strings.prefix(count).map { argument in String(decoding: argument, as: UTF8.self) }, environment: environment)
            default: throw .invalidArgument
            }
        default: throw .invalidArgument
        }
    }

    public func workingDirectory() throws(Errno) -> FilePath {
        let directory = try read { () throws(Errno) -> proc_vnodepathinfo in try information(of: pid, PROC_PIDVNODEPATHINFO) }.pvi_cdir.vip_path
        return try withUnsafeBytes(of: directory) { (bytes: UnsafeRawBufferPointer) throws(Errno) -> FilePath in
            let path = unsafe bytes.bindMemory(to: CChar.self)
            return switch (unsafe path.firstIndex(of: 0), path.baseAddress) {
            case (.some(0), _): throw .noSuchFileOrDirectory
            case (.some, let base?): unsafe FilePath(platformString: base)
            default: throw .ioError
            }
        }
    }

    public func architecture() throws(Errno) -> String? {
        let architecture = try read { () throws(Errno) -> proc_archinfo in try information(of: pid, PROC_PIDARCHINFO) }
        return unsafe macho_arch_name_for_cpu_type(architecture.p_cputype, architecture.p_cpusubtype).map { (name: UnsafePointer<CChar>) -> String in unsafe String(cString: name) }
    }

    // --- [RELATIONS]

    public func children() throws(Errno) -> [Self] {
        try read { () throws(Errno) -> [Self] in try unsafe Self.instances(PROC_PPID_ONLY, of: UInt32(bitPattern: pid)) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_ppid == pid } }
    }

    public func processGroup() throws(Errno) -> [Self] {
        try read { () throws(Errno) -> [Self] in
            let group = try information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_pgid
            return try unsafe Self.instances(PROC_PGRP_ONLY, of: group) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_pgid == pid_t(bitPattern: group) }
        }
    }

    // --- [POLICY]

    public func background() throws(Errno) -> BackgroundRequest {
        let flags: UInt32 = try read { () throws(Errno) -> UInt32 in try information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_flags }
        return BackgroundRequest(byProcess: flags & UInt32(PROC_FLAG_DARWINBG) != 0, byOthers: flags & UInt32(PROC_FLAG_EXT_DARWINBG) != 0)
    }

    public func setBackground(_ priority: BackgroundPriority) throws(Errno) {
        let value: Int32 =
            switch priority {
            case .normal: 0
            case .background: PRIO_DARWIN_BG
            }
        try requireLive()
        let outcome: Result<Void, Errno> = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), value) == 0 ? .success(()) : .failure(Errno(rawValue: errno))
        try outcome.get()
    }

    public func securityConfiguration() throws(Errno) -> os_security_config_t {
        try read { () throws(Errno) -> os_security_config_t in
            switch pid {
            case getpid(): return os_security_config_get()
            default:
                var configuration = os_security_config_t()
                switch unsafe os_security_config_get_for_proc(pid, &configuration) {
                case 0: return configuration
                default: throw Errno(rawValue: errno)
                }
            }
        }
    }

    public static func openFileLimit() throws(Errno) -> rlimit {
        var limit = rlimit()
        return switch unsafe getrlimit(RLIMIT_NOFILE, &limit) {
        case 0: limit
        default: throw Errno(rawValue: errno)
        }
    }

    public static func setOpenFileLimit(_ limit: rlimit) throws(Errno) {
        var limit = limit
        let outcome: Result<Void, Errno> = unsafe setrlimit(RLIMIT_NOFILE, &limit) == 0 ? .success(()) : .failure(Errno(rawValue: errno))
        try outcome.get()
    }

    // --- [KERNEL_TOKEN]

    public init(auditToken token: audit_token_t) throws(Errno) {
        try self.init(of: audit_token_to_pid(token))
        _ = try Self.executable(of: token)
        try requireLive()
    }

    public func auditToken() throws(ProcessError) -> audit_token_t {
        let live = { () throws(ProcessError) in try ProcessError.catching(as: ProcessError.Reason.system) { () throws(Errno) in try requireLive() } }
        try live()
        var name = mach_port_name_t()
        try requireMachSuccess(unsafe task_name_for_pid(mach_task_self_, pid, &name))
        let port = Mach.Port<Mach.SendRight>(name: name)
        var token = audit_token_t()
        let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let copied: kern_return_t = port.withBorrowedName { name in
            withUnsafeMutablePointer(to: &token) { pointer in
                unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: words) { buffer in unsafe task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), buffer, &count) }
            }
        }
        try requireMachSuccess(copied)
        try live()
        return switch Int(count) {
        case words: token
        default: throw .init(.system(.ioError))
        }
    }

    public func signal(_ signal: Int32) throws(ProcessError) {
        var token = try auditToken()
        let status = unsafe proc_signal_with_audittoken(&token, signal)
        let outcome: Result<Void, ProcessError> = status == 0 ? .success(()) : .failure(.init(.system(Errno(rawValue: status))))
        try outcome.get()
    }

    private func requireMachSuccess(_ status: kern_return_t) throws(ProcessError) {
        let outcome: Result<Void, ProcessError> = status == KERN_SUCCESS ? .success(()) : .failure(.init(.mach(MachStatus(status))))
        try outcome.get()
    }

    public func listeningPorts() throws(Errno) -> [in_port_t] {
        try read { () throws(Errno) -> [in_port_t] in
            let descriptors = try fileDescriptors(of: pid)
            let sockets: [socket_fdinfo] = descriptors.compactMap { descriptor in
                switch descriptor.proc_fdtype {
                case UInt32(PROX_FDTYPE_SOCKET):
                    var socket = socket_fdinfo()
                    let size = Int32(MemoryLayout<socket_fdinfo>.size)
                    return unsafe proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size ? socket : nil
                default: return nil
                }
            }
            return Self.parseListeningPorts(from: sockets)
        }
    }

    static func parseListeningPorts(from sockets: [socket_fdinfo]) -> [in_port_t] {
        let ports: [in_port_t] = sockets.compactMap { socket in
            let tcp = unsafe socket.psi.soi_proto.pri_tcp
            return socket.psi.soi_kind == SOCKINFO_TCP && tcp.tcpsi_state == TSI_S_LISTEN ? in_port_t(bigEndian: in_port_t(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) : nil
        }
        return Set(ports).sorted()
    }

    // --- [EVENTS]

    public func exits() -> AsyncStream<Result<ProcessExit, Errno>> { ProcessExit.watch(self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func readKernel<Value: BitwiseCopyable, Failure: Error>(_ query: (UnsafeMutableRawBufferPointer) throws(Failure) -> Void) throws(Failure) -> Value {
    try withUnsafeTemporaryAllocation(byteCount: MemoryLayout<Value>.size, alignment: MemoryLayout<Value>.alignment) { buffer throws(Failure) -> Value in
        _ = unsafe buffer.initializeMemory(as: UInt8.self, repeating: 0)
        try unsafe query(buffer)
        return unsafe buffer.load(as: Value.self)
    }
}

func information<Info: BitwiseCopyable>(of process: pid_t, _ flavor: Int32, as _: Info.Type = Info.self, argument: UInt64 = 0) throws(Errno) -> Info {
    try unsafe readKernel { buffer throws(Errno) in
        let size = Int32(buffer.count)
        errno = 0
        let written = unsafe proc_pidinfo(process, flavor, argument, buffer.baseAddress, size)
        let outcome: Result<Void, Errno> =
            switch (written, errno) {
            case (size, _): .success(())
            case (0, 0): .failure(.noSuchProcess)
            case (0, let code), (..<0, let code): .failure(Errno(rawValue: code))
            default: .failure(.ioError)
            }
        try outcome.get()
    }
}

func fileDescriptors(of pid: pid_t) throws(Errno) -> [proc_fdinfo] { try unsafe listKernel(of: proc_fdinfo.self) { buffer, size in unsafe proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, size) } }

func listKernel<Element: BitwiseCopyable>(of _: Element.Type, maxAttempts: Int = 8, minimumHeadroom: Int = 16, _ query: (UnsafeMutableRawPointer?, Int32) -> Int32) throws(Errno) -> [Element] {
    let stride = MemoryLayout<Element>.stride
    let maxCapacity = Int(Int32.max) / stride

    func read(capacity: Int, attempts: Int) throws(Errno) -> [Element] {
        var outcome: (written: Int32, code: Int32) = (0, 0)
        let listed = unsafe [Element](unsafeUninitializedCapacity: capacity) { buffer, count in
            errno = 0
            let written = unsafe query(buffer.baseAddress, Int32(buffer.count * stride))
            outcome = (written, errno)
            count = max(0, min(Int(written) / stride, buffer.count))
        }
        return switch outcome {
        case (..<0, let code): throw Errno(rawValue: code)
        case (0, let code) where code != 0: throw Errno(rawValue: code)
        case (let count, _) where Int(count) > capacity * stride || !Int(count).isMultiple(of: stride): throw .ioError
        case (let count, _) where Int(count) < capacity * stride: listed
        case _ where capacity >= maxCapacity: throw .overflow
        case _ where attempts <= 1: throw .wouldBlock
        default: try read(capacity: min(capacity * 2, maxCapacity), attempts: attempts - 1)
        }
    }

    errno = 0
    let initial = query(nil, 0)
    return switch (initial, errno) {
    case (1..., _): try read(capacity: min(Int(initial) / stride + max(Int(initial) / stride / 4, minimumHeadroom), maxCapacity), attempts: maxAttempts)
    case (0, 0): []
    case (_, let code): throw Errno(rawValue: code)
    }
}
