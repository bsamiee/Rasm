public import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import MachO.dyld.utils
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct ProcessInstance: Codable, Hashable, Sendable {
    public struct Invocation: Equatable, Sendable {
        public let arguments: [String]
        public let environment: [Environment.Key: String]?
    }

    public struct BackgroundRequest: Equatable, Sendable {
        public let byProcess: Bool
        public let byOthers: Bool
    }

    public let pid: pid_t
    public let started: UInt64

    public var startDate: Date { Date(timeIntervalSince1970: Duration.microseconds(started) / .seconds(1)) }
}

extension ProcessInstance: RawRepresentable, CustomStringConvertible {
    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "@", omittingEmptySubsequences: false)
        switch (parts.first.flatMap { pid_t($0) }, parts.dropFirst().first.flatMap { UInt64($0) }, parts.count) {
        case (let pid?, let started?, 2) where pid > 0: self.init(pid: pid, started: started)
        default: return nil
        }
    }

    public var rawValue: String { "\(pid)@\(started)" }
    public var description: String { rawValue }
}

extension ProcessInstance {
    public enum Presence: Equatable, Sendable {
        case living
        case zombie
        case gone
        case replaced
    }

    public init(of pid: pid_t) throws(Errno) { try unsafe self.init(Self.entry(of: pid)) }

    init(_ entry: kinfo_proc) {
        let start: timeval = unsafe entry.kp_proc.p_starttime
        unsafe self.init(pid: entry.kp_proc.p_pid, started: UInt64(start.tv_sec) * USEC_PER_SEC + UInt64(start.tv_usec))
    }

    init(_ process: proc_bsdinfo) { self.init(pid: pid_t(bitPattern: process.pbi_pid), started: process.pbi_start_tvsec * USEC_PER_SEC + process.pbi_start_tvusec) }

    public init(auditToken token: audit_token_t) throws(Errno) {
        try self.init(of: audit_token_to_pid(token))
        _ = try Self.executable(of: token)
        try requireLive()
    }

    public static func current() throws(Errno) -> Self { try Self(of: getpid()) }

    private static func entry(of pid: pid_t, includingZombie: Bool = false) throws(Errno) -> kinfo_proc {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = unsafe kinfo_proc()
        var size = unsafe MemoryLayout<kinfo_proc>.stride
        _ = try fileCall { unsafe sysctl(&name, u_int(name.count), &entry, &size, nil, 0) }
        return switch (size, unsafe entry.kp_proc.p_pid, unsafe Int32(entry.kp_proc.p_stat)) {
        case (0, _, _), (_, ...0, _): throw .noSuchProcess
        case (_, _, SZOMB) where !includingZombie: throw .noSuchProcess
        default: unsafe entry
        }
    }

    private func requireLive() throws(Errno) {
        let record = try unsafe Self.entry(of: pid)
        switch unsafe (Self(record), record.kp_proc.p_flag & P_WEXIT) {
        case (self, 0): ()
        default: throw .noSuchProcess
        }
    }

    func read<Value>(_ body: () throws(Errno) -> Value) throws(Errno) -> Value {
        try requireLive()
        let outcome = Result(catching: body)
        try requireLive()
        return try outcome.get()
    }

    package func read<Value, Failure: Error>(exited: Failure, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        switch Result(catching: { () throws(Errno) in try read { Result(catching: body) } }) {
        case .success(let outcome): try outcome.get()
        case .failure: throw exited
        }
    }

    // --- [LIVENESS]

    public func presence() throws(Errno) -> Presence {
        do throws(Errno) {
            let record = try unsafe Self.entry(of: pid, includingZombie: true)
            return switch (unsafe Self(record), unsafe Int32(record.kp_proc.p_stat)) {
            case (self, SZOMB): .zombie
            case (self, _): .living
            default: .replaced
            }
        } catch where error == .noSuchProcess { return .gone }
    }

    public var hasExited: Bool {
        switch Result(catching: presence) {
        case .success(.zombie), .success(.gone), .success(.replaced): true
        case .success(.living), .failure: false
        }
    }

    // --- [SPAWNING]

    @discardableResult public static func spawn(
        executable: FilePath, arguments: [String] = [], environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false, discardStandardIO: Bool = true,
        input: FileDescriptor? = nil
    ) throws(Errno) -> Self {
        var attributes: posix_spawnattr_t?
        try checkPOSIX(unsafe posix_spawnattr_init(&attributes))
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
        var (blocked, reset) = (sigset_t(), sigset_t())
        _ = unsafe (sigemptyset(&blocked), sigfillset(&reset), sigdelset(&reset, SIGKILL), sigdelset(&reset, SIGSTOP))
        try checkPOSIX(unsafe posix_spawnattr_setsigmask(&attributes, &blocked))
        try checkPOSIX(unsafe posix_spawnattr_setsigdefault(&attributes, &reset))
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | (createSession ? POSIX_SPAWN_SETSID : 0)
        try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, Int16(flags)))
        var actions: posix_spawn_file_actions_t?
        try checkPOSIX(unsafe posix_spawn_file_actions_init(&actions))
        defer { _ = unsafe posix_spawn_file_actions_destroy(&actions) }
        _ = try [(STDIN_FILENO, O_RDONLY), (STDOUT_FILENO, O_WRONLY), (STDERR_FILENO, O_WRONLY)].map { descriptor, access throws(Errno) in
            try checkPOSIX(
                discardStandardIO ? unsafe posix_spawn_file_actions_addopen(&actions, descriptor, _PATH_DEVNULL, access, 0) : unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor))
        }
        switch input {
        case let input?: try checkPOSIX(unsafe posix_spawn_file_actions_adddup2(&actions, input.rawValue, STDIN_FILENO))
        case nil: ()
        }
        switch workingDirectory {
        case let directory?: try checkPOSIX(unsafe directory.withPlatformString { path in unsafe posix_spawn_file_actions_addchdir(&actions, path) })
        case nil: ()
        }
        var pid: pid_t = 0
        try unsafe withCStringArray([executable.string] + arguments) { argv throws(Errno) in
            let start = { (variables: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) in
                try checkPOSIX(unsafe executable.withPlatformString { path in unsafe posix_spawn(&pid, path, &actions, &attributes, argv, variables) })
            }
            switch environment {
            case let custom?: try unsafe withCStringArray(custom.map { key, value in "\(key)=\(value)" }, start)
            case nil: try unsafe start(environ)
            }
        }
        let reaper = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        reaper.setEventHandler { [pid] in
            _ = Result { () throws(Errno) in try fileCall(retryingInterrupts: true) { waitpid(pid, nil, 0) } }
            reaper.cancel()
        }
        defer { reaper.activate() }
        return try unsafe Self(entry(of: pid, includingZombie: true))
    }

    private static func withCStringArray<Value>(_ strings: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) -> Value) throws(Errno) -> Value {
        var pointers: [UnsafeMutablePointer<CChar>?] = unsafe strings.map { string in unsafe strdup(string) }
        defer { unsafe pointers.forEach { pointer in unsafe free(pointer) } }
        unsafe pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { buffer throws(Errno) in
            switch buffer.baseAddress {
            case let base?: try unsafe body(base)
            case nil: throw .noMemory
            }
        }
    }

    // --- [ENUMERATION]

    public static func currentUser() throws(Errno) -> [Self] {
        let (effective, real): (uid_t, uid_t) = (geteuid(), getuid())
        return try unsafe instances(PROC_UID_ONLY, of: effective) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_ucred.cr_uid == effective && row.kp_eproc.e_pcred.p_ruid == real }
    }

    public static func all(executing matching: (FilePath) -> Bool) throws(Errno) -> [Self] {
        try present(in: pids()) { pid throws(Errno) in
            let instance = try Self(of: pid)
            return matching(try instance.executable()) ? instance : nil
        }
    }

    public func children() throws(Errno) -> [Self] {
        try read { () throws(Errno) -> [Self] in try unsafe Self.instances(PROC_PPID_ONLY, of: UInt32(bitPattern: pid)) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_ppid == pid } }
    }

    public func processGroup() throws(Errno) -> [Self] {
        try read { () throws(Errno) -> [Self] in
            let group = try information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_pgid
            return try unsafe Self.instances(PROC_PGRP_ONLY, of: group) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_pgid == pid_t(bitPattern: group) }
        }
    }

    static func instances(_ filter: Int32, of id: UInt32, where member: (kinfo_proc) -> Bool) throws(Errno) -> [Self] {
        try present(in: pids(filter, of: id)) { pid throws(Errno) in
            let row: kinfo_proc = try unsafe entry(of: pid)
            return unsafe member(row) ? Self(row) : nil
        }
    }

    private static func present(in pids: [pid_t], _ read: (pid_t) throws(Errno) -> Self?) throws(Errno) -> [Self] {
        try pids.map { pid throws(Errno) in do throws(Errno) { return try read(pid) } catch where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) { return nil } }.compactMap(\.self)
    }

    private static func pids(_ filter: Int32 = PROC_ALL_PIDS, of id: UInt32 = 0) throws(Errno) -> [pid_t] {
        try unsafe listKernel(of: pid_t.self) { buffer, size in unsafe proc_listpids(UInt32(filter), id, buffer, size) }
    }

    // --- [EXECUTION]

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

    public func executable() throws(Errno) -> FilePath { try read { () throws(Errno) in try Self.executable { path, capacity in unsafe proc_pidpath(pid, &path, capacity) } } }

    public static func executable(of token: audit_token_t) throws(Errno) -> FilePath {
        var token = token
        return try executable { path, capacity in unsafe proc_pidpath_audittoken(&token, &path, capacity) }
    }

    private static func executable(_ query: (inout [CChar], UInt32) -> Int32) throws(Errno) -> FilePath {
        try FilePath(capacity: 4 * Int(PROC_PIDPATHINFO_SIZE)) { path, capacity in
            errno = ENOENT
            let length = query(&path, UInt32(capacity))
            return length > 0 ? length : -1
        }
    }

    public func invocation() throws(Errno) -> Invocation {
        try read { () throws(Errno) in
            var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var area = [UInt8](repeating: 0, count: try fileCall { sysconf(_SC_ARG_MAX) } + MemoryLayout<Int32>.size)
            var size = area.count
            _ = try fileCall { unsafe sysctl(&name, u_int(name.count), &area, &size, nil, 0) }
            return try Self.parseInvocation(from: Array(area.prefix(size)))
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
        let path = withUnsafeBytes(of: directory) { bytes in unsafe FilePath(platformString: Array(bytes.bindMemory(to: CChar.self))) }
        return switch path.isEmpty {
        case true: throw .noSuchFileOrDirectory
        case false: path
        }
    }

    public func controllingTerminal() throws(Errno) -> String? {
        let device: dev_t = try read { () throws(Errno) -> dev_t in try unsafe Self.entry(of: pid).kp_eproc.e_tdev }
        return switch device {
        case -1: nil
        default: unsafe devname(device, S_IFCHR).map { name in unsafe String(cString: name) }
        }
    }

    public func architecture() throws(Errno) -> String? {
        let architecture = try read { () throws(Errno) -> proc_archinfo in try information(of: pid, PROC_PIDARCHINFO) }
        return unsafe macho_arch_name_for_cpu_type(architecture.p_cputype, architecture.p_cpusubtype).map { (name: UnsafePointer<CChar>) -> String in unsafe String(cString: name) }
    }

    // --- [RESOURCES]

    public func listeningPorts() throws(Errno) -> [in_port_t] {
        try read { () throws(Errno) in
            let ports = try fileDescriptors(of: pid).filter { descriptor in descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) }.compactMap { descriptor -> in_port_t? in
                var socket = socket_fdinfo()
                let read = unsafe proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, Int32(MemoryLayout<socket_fdinfo>.size))
                let connection = unsafe socket.psi.soi_proto.pri_tcp
                return switch (Int(read), Int(socket.psi.soi_kind), connection.tcpsi_state) {
                case (MemoryLayout<socket_fdinfo>.size, SOCKINFO_TCP, TSI_S_LISTEN): in_port_t(bigEndian: in_port_t(truncatingIfNeeded: connection.tcpsi_ini.insi_lport))
                default: nil
                }
            }
            return Set(ports).sorted()
        }
    }

    public static func openFileLimit() throws(Errno) -> rlimit {
        var limit = rlimit()
        _ = try fileCall { unsafe getrlimit(RLIMIT_NOFILE, &limit) }
        return limit
    }

    public static func setOpenFileLimit(_ limit: rlimit) throws(Errno) {
        var limit = limit
        _ = try fileCall { unsafe setrlimit(RLIMIT_NOFILE, &limit) }
    }

    // --- [POLICY]

    public func background() throws(Errno) -> BackgroundRequest {
        let flags: UInt32 = try read { () throws(Errno) -> UInt32 in try information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_flags }
        return BackgroundRequest(byProcess: flags & UInt32(PROC_FLAG_DARWINBG) != 0, byOthers: flags & UInt32(PROC_FLAG_EXT_DARWINBG) != 0)
    }

    public func setBackground(_ isBackground: Bool) throws(Errno) {
        try requireLive()
        _ = try fileCall { setpriority(PRIO_DARWIN_PROCESS, id_t(pid), isBackground ? PRIO_DARWIN_BG : 0) }
    }

    public func securityConfiguration() throws(Errno) -> os_security_config_t {
        try read { () throws(Errno) -> os_security_config_t in
            switch pid {
            case getpid(): return os_security_config_get()
            default:
                var configuration = os_security_config_t()
                _ = try fileCall { unsafe os_security_config_get_for_proc(pid, &configuration) }
                return configuration
            }
        }
    }

    // --- [AUDIT_TOKENS]

    public func auditToken() throws(ProcessError) -> audit_token_t {
        let live = { () throws(ProcessError) in try ProcessError.catching { try requireLive() } }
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
        default: throw .system(.ioError)
        }
    }

    private func requireMachSuccess(_ status: kern_return_t) throws(ProcessError) {
        switch status {
        case KERN_SUCCESS: ()
        default: throw .mach(MachStatus(status))
        }
    }

    public func signal(_ signal: Int32) throws(ProcessError) {
        var token = try auditToken()
        try ProcessError.catching { try checkPOSIX(unsafe proc_signal_with_audittoken(&token, signal)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func checkPOSIX(_ status: Int32) throws(Errno) {
    switch status {
    case 0: ()
    case let code: throw Errno(rawValue: code)
    }
}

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
        switch unsafe (proc_pidinfo(process, flavor, argument, buffer.baseAddress, size), errno) {
        case (size, _): ()
        case (0, 0): throw .noSuchProcess
        case (...0, let code): throw Errno(rawValue: code)
        default: throw .ioError
        }
    }
}

func fileDescriptors(of pid: pid_t) throws(Errno) -> [proc_fdinfo] { try unsafe listKernel(of: proc_fdinfo.self) { buffer, size in unsafe proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, size) } }

func listKernel<Element: BitwiseCopyable>(of _: Element.Type, capacity: Int = 0, _ query: (UnsafeMutableRawPointer?, Int32) -> Int32) throws(Errno) -> [Element] {
    let stride = MemoryLayout<Element>.stride
    let (listed, written) = try withUnsafeTemporaryAllocation(of: Element.self, capacity: capacity) { buffer throws(Errno) -> ([Element], Int) in
        let bytes = UnsafeMutableRawBufferPointer(buffer)
        errno = 0
        return switch unsafe (Int(query(capacity == 0 ? nil : bytes.baseAddress, Int32(clamping: bytes.count))), errno) {
        case (0, let code) where code != 0: throw Errno(rawValue: code)
        case (..<0, let code): throw Errno(rawValue: code)
        case (let written, _): unsafe (Array(buffer.prefix(written / stride)), written)
        }
    }
    return switch written {
    case 0, ..<(capacity * stride): listed
    default: try unsafe listKernel(of: Element.self, capacity: max(written / stride * 5 / 4 + 16, capacity * 2), query)
    }
}
