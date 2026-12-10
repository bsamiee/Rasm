package import Darwin
import Errors
import Foundation
import MachO.dyld.utils
package import Subprocess
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct ProcessInstance: Codable, Hashable, Sendable {
    package struct Invocation: Equatable, Sendable {
        package let arguments: [String]
        package let environment: [Environment.Key: String]?
    }

    package struct BackgroundRequest: Equatable, Sendable {
        package let byProcess: Bool
        package let byOthers: Bool
    }

    package let pid: pid_t
    package let started: UInt64
}

extension ProcessInstance: RawRepresentable, CustomStringConvertible {
    package var rawValue: String { "\(pid)@\(started)" }
    package var description: String { rawValue }

    package init?(rawValue: String) {
        let parts = rawValue.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, let started = UInt64(parts[1]) else { return nil }
        self.init(pid: pid, started: started)
    }
}

extension ProcessInstance {
    // --- [IDENTITY]

    private static let pathInfoMaxSize: Int = 4 * Int(MAXPATHLEN)

    package init(of pid: pid_t) throws(Errno) {
        try unsafe self.init(Self.entry(of: pid))
    }

    init(_ entry: kinfo_proc) {
        let start: timeval = unsafe entry.kp_proc.p_starttime
        unsafe self.init(pid: entry.kp_proc.p_pid, started: UInt64(start.tv_sec) * USEC_PER_SEC + UInt64(start.tv_usec))
    }

    init(_ process: proc_bsdinfo) {
        self.init(pid: pid_t(bitPattern: process.pbi_pid), started: process.pbi_start_tvsec * USEC_PER_SEC + process.pbi_start_tvusec)
    }

    package var hasExited: Bool {
        do throws(Errno) {
            return try Self(of: pid) != self
        } catch  where error == .noSuchProcess {
            return true
        } catch {
            return false
        }
    }

    var absence: ProcessError { ProcessError(subject: rawValue, reason: .system(.noSuchProcess)) }

    func read<Value, Failure: Error>(exited: Failure, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        let value = Result(catching: body)
        guard !hasExited else { throw exited }
        return try value.get()
    }

    package static func current() throws(ProcessError) -> Self {
        let pid: pid_t = getpid()
        do throws(Errno) { return try Self(of: pid) } catch { throw ProcessError(subject: String(pid), reason: .system(error)) }
    }

    package static func name(of pid: pid_t) -> String? {
        var name = [CChar](repeating: 0, count: MemoryLayout.size(ofValue: proc_bsdinfo().pbi_name))
        let length = unsafe proc_name(pid, &name, UInt32(name.count))
        return length > 0 ? String(decoding: name.prefix(Int(length)).map { byte in UInt8(bitPattern: byte) }, as: UTF8.self) : nil
    }

    private static func entry(of pid: pid_t) throws(Errno) -> kinfo_proc {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var entry = unsafe kinfo_proc()
        var size = unsafe MemoryLayout<kinfo_proc>.stride
        guard unsafe sysctl(&name, u_int(name.count), &entry, &size, nil, 0) == 0 else { throw Errno(rawValue: errno) }
        guard size > 0, unsafe Int32(entry.kp_proc.p_stat) != SZOMB else { throw .noSuchProcess }
        return unsafe entry
    }

    private static func pids(_ filter: Int32 = PROC_ALL_PIDS, of id: UInt32 = 0) throws(Errno) -> [pid_t] {
        try unsafe listKernel(of: pid_t.self) { buffer, size in
            unsafe proc_listpids(UInt32(filter), id, buffer, size)
        }
    }

    static func instances(_ filter: Int32, of id: UInt32, where member: (kinfo_proc) -> Bool) throws(Errno) -> [Self] {
        try pids(filter, of: id).map { (pid: pid_t) throws(Errno) -> Self? in
            do throws(Errno) {
                let row: kinfo_proc = try unsafe entry(of: pid)
                return unsafe member(row) ? Self(row) : nil
            } catch  where error == .noSuchProcess {
                return nil
            }
        }
        .compactMap(\.self)
    }

    package static func currentUser() throws(Errno) -> [Self] {
        let (effective, real): (uid_t, uid_t) = (geteuid(), getuid())
        return try unsafe instances(PROC_UID_ONLY, of: effective) { (row: kinfo_proc) -> Bool in
            unsafe row.kp_eproc.e_ucred.cr_uid == effective && row.kp_eproc.e_pcred.p_ruid == real
        }
    }

    package static func all(executing matching: (FilePath) -> Bool) throws(Errno) -> [Self] {
        try pids().map { (pid: pid_t) throws(Errno) -> Self? in
            do throws(Errno) {
                let instance = try Self(of: pid)
                return matching(try instance.executable()) ? instance : nil
            } catch  where [.noSuchProcess, .noSuchFileOrDirectory].contains(error) {
                return nil
            }
        }
        .compactMap(\.self)
    }

    package func executable() throws(Errno) -> FilePath {
        try read(exited: .noSuchProcess) { () throws(Errno) -> FilePath in
            var path = [CChar](repeating: 0, count: Self.pathInfoMaxSize)
            guard unsafe proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { throw Errno(rawValue: errno) }
            return FilePath(platformString: path)
        }
    }

    package static func executable(of token: audit_token_t) throws(Errno) -> FilePath {
        var token = token
        var path = [CChar](repeating: 0, count: pathInfoMaxSize)
        guard unsafe proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0 else { throw Errno(rawValue: errno) }
        return FilePath(platformString: path)
    }

    // --- [EXECUTION]

    package func invocation() throws(Errno) -> Invocation {
        let area: [UInt8] = try read(exited: .noSuchProcess) { () throws(Errno) -> [UInt8] in
            var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size: Int = 0
            guard unsafe sysctl(&name, u_int(name.count), nil, &size, nil, 0) == 0 else { throw Errno(rawValue: errno) }
            var status: Int32 = 0
            let area = unsafe [UInt8](unsafeUninitializedCapacity: size) { buffer, written in
                status = unsafe sysctl(&name, u_int(name.count), buffer.baseAddress, &size, nil, 0) == 0 ? 0 : errno
                written = status == 0 ? size : 0
            }
            guard status == 0 else { throw Errno(rawValue: status) }
            return area
        }
        return try Self.parseInvocation(from: area)
    }

    static func parseInvocation(from area: [UInt8]) throws(Errno) -> Invocation {
        guard area.count >= MemoryLayout<Int32>.size else { throw .invalidArgument }
        let argumentCount = Int(area.span.bytes.load(fromByteOffset: 0, as: Int32.self))
        guard argumentCount >= 0 else { throw .invalidArgument }
        let pathLength: Int = area.dropFirst(MemoryLayout<Int32>.size).prefix { (byte: UInt8) -> Bool in byte != 0 }.count
        let strings = area.dropFirst(MemoryLayout<Int32>.size + (pathLength / MemoryLayout<user_addr_t>.size + 1) * MemoryLayout<user_addr_t>.size)
            .split(separator: 0, omittingEmptySubsequences: false)
            .dropLast()
        let variables = strings.dropFirst(argumentCount)
        let environment: [Environment.Key: String]? = variables.firstIndex(where: \.isEmpty).map { (end: Int) -> [Environment.Key: String] in
            Dictionary(
                variables[..<end].compactMap { (variable: ArraySlice<UInt8>) -> (Environment.Key, String)? in
                    guard let equals = variable.firstIndex(of: UInt8(ascii: "=")), let key = Environment.Key(rawValue: String(decoding: variable[..<equals], as: UTF8.self)) else { return nil }
                    return (key, String(decoding: variable[variable.index(after: equals)...], as: UTF8.self))
                }
            ) { first, _ in first }
        }
        return Invocation(arguments: strings.prefix(argumentCount).map { (argument: ArraySlice<UInt8>) -> String in String(decoding: argument, as: UTF8.self) }, environment: environment)
    }

    package func workingDirectory() throws(Errno) -> FilePath {
        let directory = try read(exited: .noSuchProcess) { () throws(Errno) -> proc_vnodepathinfo in try information(of: pid, PROC_PIDVNODEPATHINFO, proc_vnodepathinfo()) }.pvi_cdir.vip_path
        return withUnsafePointer(to: directory) { path in
            unsafe path.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: directory)) { path in unsafe FilePath(platformString: path) }
        }
    }

    package func architecture() throws(Errno) -> String? {
        let architecture = try read(exited: .noSuchProcess) { () throws(Errno) -> proc_archinfo in try information(of: pid, PROC_PIDARCHINFO, proc_archinfo()) }
        return unsafe macho_arch_name_for_cpu_type(architecture.p_cputype, architecture.p_cpusubtype).map { (name: UnsafePointer<CChar>) -> String in unsafe String(cString: name) }
    }

    // --- [RELATIONS]

    package func children() throws(Errno) -> [Self] {
        try read(exited: .noSuchProcess) { () throws(Errno) -> [Self] in
            try unsafe Self.instances(PROC_PPID_ONLY, of: UInt32(bitPattern: pid)) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_ppid == pid }
        }
    }

    package func processGroup() throws(Errno) -> [Self] {
        let group: UInt32 = try read(exited: .noSuchProcess) { () throws(Errno) -> UInt32 in try information(of: pid, PROC_PIDT_SHORTBSDINFO, proc_bsdshortinfo()).pbsi_pgid }
        return try unsafe Self.instances(PROC_PGRP_ONLY, of: group) { (row: kinfo_proc) -> Bool in unsafe row.kp_eproc.e_pgid == pid_t(bitPattern: group) }
    }

    // --- [POLICY]

    package func background() throws(Errno) -> BackgroundRequest {
        let flags: UInt32 = try read(exited: .noSuchProcess) { () throws(Errno) -> UInt32 in try information(of: pid, PROC_PIDT_SHORTBSDINFO, proc_bsdshortinfo()).pbsi_flags }
        return BackgroundRequest(byProcess: flags & UInt32(PROC_FLAG_DARWINBG) != 0, byOthers: flags & UInt32(PROC_FLAG_EXT_DARWINBG) != 0)
    }

    package func setBackground(_ background: Bool) throws(Errno) {
        try read(exited: .noSuchProcess) { () throws(Errno) -> Void in
            guard setpriority(PRIO_DARWIN_PROCESS, id_t(pid), background ? PRIO_DARWIN_BG : 0) == 0 else { throw Errno(rawValue: errno) }
        }
    }

    package func securityConfiguration() throws(Errno) -> os_security_config_t {
        try read(exited: .noSuchProcess) { () throws(Errno) -> os_security_config_t in
            guard pid != getpid() else { return os_security_config_get() }
            var configuration = os_security_config_t()
            guard unsafe os_security_config_get_for_proc(pid, &configuration) == 0 else { throw Errno(rawValue: errno) }
            return configuration
        }
    }

    package static func openFileLimit() throws(Errno) -> rlimit {
        var limit = rlimit()
        guard unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0 else { throw Errno(rawValue: errno) }
        return limit
    }

    package static func setOpenFileLimit(_ limit: rlimit) throws(Errno) {
        var limit = limit
        guard unsafe setrlimit(RLIMIT_NOFILE, &limit) == 0 else { throw Errno(rawValue: errno) }
    }

    // --- [KERNEL_TOKEN]

    package init(auditToken token: audit_token_t) throws(Errno) {
        try self.init(of: audit_token_to_pid(token))
        _ = try Self.executable(of: token)
    }

    package func auditToken() throws(ProcessError) -> audit_token_t {
        try read(exited: absence) { () throws(ProcessError) -> audit_token_t in
            var name = mach_port_name_t()
            let found = unsafe task_name_for_pid(mach_task_self_, pid, &name)
            guard found == KERN_SUCCESS else { throw ProcessError(subject: rawValue, reason: .mach(MachStatus(found))) }
            let port = Mach.Port<Mach.SendRight>(name: name)
            var words = [integer_t](repeating: 0, count: MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
            var count = mach_msg_type_number_t(words.count)
            let copied: kern_return_t = port.withBorrowedName { (name: mach_port_name_t) -> kern_return_t in unsafe task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), &words, &count) }
            guard copied == KERN_SUCCESS else { throw ProcessError(subject: rawValue, reason: .mach(MachStatus(copied))) }
            return words.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> audit_token_t in unsafe bytes.loadUnaligned(as: audit_token_t.self) }
        }
    }

    package func signal(_ signal: Int32) throws(ProcessError) {
        var token = try auditToken()
        let status = unsafe proc_signal_with_audittoken(&token, signal)
        guard status == 0 else { throw ProcessError(subject: rawValue, reason: .system(Errno(rawValue: status))) }
    }

    package func listeningPorts() throws(Errno) -> [in_port_t] {
        try read(exited: .noSuchProcess) { () throws(Errno) -> [in_port_t] in
            let descriptors = try fileDescriptors(of: pid)
            let sockets: [socket_fdinfo] = descriptors.compactMap { descriptor in
                var socket = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard descriptor.proc_fdtype == PROX_FDTYPE_SOCKET, unsafe proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return nil }
                return socket
            }
            return Self.parseListeningPorts(from: sockets)
        }
    }

    static func parseListeningPorts(from sockets: [socket_fdinfo]) -> [in_port_t] {
        let ports: [in_port_t] = sockets.compactMap { socket in
            let tcp = unsafe socket.psi.soi_proto.pri_tcp
            return socket.psi.soi_kind == SOCKINFO_TCP && tcp.tcpsi_state == TSI_S_LISTEN
                ? in_port_t(bigEndian: in_port_t(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
                : nil
        }
        return Set(ports).sorted()
    }

    // --- [EVENTS]

    package func exits() -> AsyncStream<Result<ProcessExit, Errno>> {
        ProcessExit.watch(self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func information<Info: BitwiseCopyable>(of process: pid_t, _ flavor: Int32, _ empty: Info, argument: UInt64 = 0) throws(Errno) -> Info {
    var info = empty
    let size = Int32(MemoryLayout<Info>.size)
    errno = 0
    let written = unsafe proc_pidinfo(process, flavor, argument, &info, size)
    switch (written, errno) {
        case (size, _): return info
        case (0, 0): throw .noSuchProcess
        case (0, let code): throw Errno(rawValue: code)
        default: throw written < 0 ? Errno(rawValue: errno) : .ioError
    }
}

func fileDescriptors(of pid: pid_t) throws(Errno) -> [proc_fdinfo] {
    try unsafe listKernel(of: proc_fdinfo.self) { buffer, size in
        unsafe proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, size)
    }
}

func listKernel<Element>(of _: Element.Type, _ query: (UnsafeMutableRawPointer?, Int32) -> Int32) throws(Errno) -> [Element] {
    let stride = MemoryLayout<Element>.stride
    let maxCapacity = Int(Int32.max) / stride
    errno = 0
    let initial = query(nil, 0)
    guard initial >= 0 else { throw Errno(rawValue: errno) }
    guard initial > 0 else {
        let code = errno
        guard code == 0 else { throw Errno(rawValue: code) }
        return []
    }
    func attempt(capacity: Int, remaining: Int) throws(Errno) -> [Element] {
        let bounded = min(capacity + max(capacity / 4, 16), maxCapacity)
        var outcome: (written: Int32, code: Int32) = (0, 0)
        let listed = unsafe [Element](unsafeUninitializedCapacity: bounded) { buffer, count in
            errno = 0
            let written = unsafe query(buffer.baseAddress, Int32(buffer.count * stride))
            outcome = (written, errno)
            count = written > 0 ? Int(written) / stride : 0
        }
        guard outcome.written >= 0 else { throw Errno(rawValue: outcome.code) }
        if outcome.written == 0 {
            guard outcome.code == 0 else { throw Errno(rawValue: outcome.code) }
            return []
        }
        guard listed.count >= bounded, bounded < maxCapacity, remaining > 1 else { return listed }
        return try attempt(capacity: min(bounded * 2, maxCapacity), remaining: remaining - 1)
    }
    return try attempt(capacity: Int(initial) / stride, remaining: 8)
}
