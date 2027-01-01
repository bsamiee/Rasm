internal import Algorithms
public import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import MachO.dyld.utils
internal import MemberwiseInit
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ProcessInstance: Codable, Hashable, Sendable {
    public struct BackgroundRequest: Equatable, Sendable {
        public let byProcess: Bool
        public let byOthers: Bool
    }

    public struct OpenFile: Hashable, Sendable {
        public let descriptor: Int32
        public let path: FilePath?
        public let device: DeviceID
        public let inode: Inode
        public let mode: FileMode
        public let offset: off_t
        public let size: off_t
    }

    public enum Scope: Sendable {
        case everyone
        case user(uid_t = geteuid())
        case children(of: ProcessInstance)
        case group(of: ProcessInstance)
        case opening(FilePath, isVolume: Bool = false, countingWatchers: Bool = true)
    }

    public enum Presence: Equatable, Sendable {
        case living
        case zombie
        case gone
        case replaced
    }

    struct Record {
        let instance: ProcessInstance
        let user: (effective: uid_t, real: uid_t)
        let terminal: dev_t
        let hasEnded: Bool
    }

    public let pid: pid_t
    public let started: UInt64

    public var startDate: Date { Date(timeIntervalSince1970: Duration.microseconds(started) / .seconds(1)) }
}

extension ProcessInstance.Record {
    init(_ process: proc_bsdinfo) {
        self.init(
            instance: ProcessInstance(process), user: (process.pbi_uid, process.pbi_ruid), terminal: dev_t(bitPattern: process.e_tdev),
            hasEnded: process.pbi_status == UInt32(SZOMB) || process.pbi_flags & UInt32(PROC_FLAG_INEXIT) != 0)
    }

    init(_ entry: kinfo_proc) {
        let (process, session) = unsafe (entry.kp_proc, entry.kp_eproc)
        let started = unsafe UInt64(process.p_starttime.tv_sec) * USEC_PER_SEC + UInt64(process.p_starttime.tv_usec)
        unsafe self.init(
            instance: ProcessInstance(pid: process.p_pid, started: started), user: (session.e_ucred.cr_uid, session.e_pcred.p_ruid), terminal: session.e_tdev,
            hasEnded: Int32(process.p_stat) == SZOMB || process.p_flag & P_WEXIT != 0)
    }

    func living(as user: uid_t? = nil) -> ProcessInstance? { instance.pid > 0 && !hasEnded && (user.map { user in self.user == (user, user) } ?? true) ? instance : nil }
}

extension ProcessInstance: RawRepresentable, CustomStringConvertible {
    public init?(rawValue: String) {
        let parts = rawValue.split(separator: "@", maxSplits: 1)
        switch (parts.first.flatMap { part in pid_t(part) }, parts.last.flatMap { part in UInt64(part) }) {
        case (let pid?, let started?) where pid > 0 && "\(pid)@\(started)" == rawValue: self.init(pid: pid, started: started)
        default: return nil
        }
    }

    public var rawValue: String { "\(pid)@\(started)" }
    public var description: String { rawValue }
}

extension ProcessInstance {
    public init(of pid: pid_t) throws(Errno) { self = try Self.record(of: pid).instance }

    public init(auditToken token: audit_token_t) throws(Errno) {
        try self.init(of: audit_token_to_pid(token))
        try read { () throws(Errno) in _ = try Self.executable(of: token) }
    }

    init(_ process: proc_bsdinfo) { self.init(pid: pid_t(bitPattern: process.pbi_pid), started: process.pbi_start_tvsec * USEC_PER_SEC + process.pbi_start_tvusec) }

    public static func current() throws(Errno) -> Self { try Self(of: getpid()) }

    static func record(of pid: pid_t, includingEnded: Bool = false) throws(Errno) -> Record {
        switch try entry(of: pid) {
        case let record? where record.instance.pid == pid && (includingEnded || !record.hasEnded): record
        default: throw .noSuchProcess
        }
    }

    private static func entry(of pid: pid_t) throws(Errno) -> Record? {
        do throws(Errno) { return try Record(information(of: pid, PROC_PIDTBSDINFO, as: proc_bsdinfo.self, argument: 1)) } catch .notPermitted {
            return try unsafe entries(KERN_PROC_PID, pid).first.map { (entry: kinfo_proc) -> Record in unsafe Record(entry) }
        }
    }

    // --- [LIVENESS]

    public var hasExited: Bool {
        switch Result(catching: presence) {
        case .success(.zombie), .success(.gone), .success(.replaced): true
        case .success(.living), .failure: false
        }
    }

    public func presence() throws(Errno) -> Presence {
        do throws(Errno) {
            let record = try Self.record(of: pid, includingEnded: true)
            return record.instance != self ? .replaced : record.hasEnded ? .zombie : .living
        } catch .noSuchProcess { return .gone }
    }

    package func read<Value>(_ body: () throws(Errno) -> Value) throws(Errno) -> Value { try read(mapping: { $0 }, body) }

    package func read<Value, Failure: Error>(mapping map: (Errno) -> Failure, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        try Failure.require(pid > 0, map(.noSuchProcess))
        let result = Result(catching: body)
        return switch (Result(catching: requireLive), result) {
        case (.failure(.noSuchProcess), _): throw map(.noSuchProcess)
        case (_, .failure(let failure)): throw failure
        case (.failure(let failure), _): throw map(failure)
        case (.success, .success(let value)): value
        }
    }

    @discardableResult func requireLive() throws(Errno) -> Record {
        let record = try Self.record(of: pid)
        try Errno.require(record.instance == self, .noSuchProcess)
        return record
    }

    func sample<Value>(_ body: () throws(Errno) -> (Value, proc_bsdinfo)) throws(Errno) -> Value {
        try Errno.require(pid > 0, .noSuchProcess)
        return switch Result(catching: body) {
        case .failure(let failure): throw hasExited ? .noSuchProcess : failure
        case .success(let (value, process)) where Record(process).living() == self: value
        case .success: throw .noSuchProcess
        }
    }

    // --- [ENUMERATION]

    public static func all(in scope: Scope = .everyone, executing matches: ((FilePath) -> Bool)? = nil) throws(Errno) -> [Self] {
        let instances =
            switch scope {
            case .everyone: try unsafe entries(KERN_PROC_ALL, 0).compactMap { entry in unsafe Record(entry).living() }
            case .user(let user): try unsafe entries(KERN_PROC_UID, Int32(bitPattern: user)).compactMap { entry in unsafe Record(entry).living(as: user) }
            case .children(let parent):
                try parent.read { () throws(Errno) in
                    try listed { () throws(Errno) in
                        try unsafe listKernel(of: pid_t.self) { buffer, size throws(Errno) in
                            try processByteCount { unsafe proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(bitPattern: parent.pid), buffer, size) }
                        }
                    }
                }
            case .group(let member):
                try member.read { () throws(Errno) in
                    let members = try living(inGroup: fileCall { getpgid(member.pid) })
                    try Errno.require(members.contains(member), .resourceTemporarilyUnavailable)
                    return members
                }
            case .opening(let path, let isVolume, let countsWatchers):
                try listed { () throws(Errno) in
                    let options = (isVolume ? PROC_LISTPIDSPATH_PATH_IS_VOLUME : 0) | (countsWatchers ? 0 : PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
                    return try unsafe listKernel(of: pid_t.self) { buffer, size throws(Errno) in
                        try processByteCount(allowingEmpty: unsafe buffer != nil) {
                            unsafe path.withPlatformString { path in unsafe proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, UInt32(options), buffer, size) }
                        }
                    }
                }
            }
        return try matches.map { matches throws(Errno) in
            try present(instances) { instance throws(Errno) in
                do throws(Errno) { return try matches(instance.executable()) ? instance.requireLive().instance : nil } catch .noSuchFileOrDirectory { return nil }
            }
        } ?? instances
    }

    static func listed(_ pids: () throws(Errno) -> [pid_t]) throws(Errno) -> [Self] {
        let found = try present(pids().lazy.filter { $0 > 0 }.uniqued()) { pid throws(Errno) in try Self(of: pid) }
        let remaining = Set(found.isEmpty ? [] : try pids())
        return try present(found.lazy.filter { remaining.contains($0.pid) }) { instance throws(Errno) in try instance.requireLive().instance }
    }

    static func living(inGroup group: pid_t) throws(Errno) -> [Self] {
        try unsafe entries(KERN_PROC_PGRP, group).compactMap { entry in unsafe entry.kp_eproc.e_pgid == group ? Record(entry).living() : nil }
    }

    private static func present<Element>(_ elements: some Sequence<Element>, _ read: (Element) throws(Errno) -> Self?) throws(Errno) -> [Self] {
        try elements.map { element throws(Errno) in do throws(Errno) { return try read(element) } catch .noSuchProcess { return nil } }.compactMap(\.self)
    }

    private static func entries(_ selector: Int32, _ id: Int32) throws(Errno) -> [kinfo_proc] {
        try unsafe listKernel(of: kinfo_proc.self) { buffer, size throws(Errno) in
            do throws(Errno) { return try unsafe controlBytes([CTL_KERN, KERN_PROC, selector, id], into: buffer, size: size) } catch where error == .noMemory && size > 0 { return size }
        }
    }

    // --- [EXECUTION]

    public func name() throws(Errno) -> String? { try read { () throws(Errno) in try Self.processName(of: pid) } }

    public static func name(of pid: pid_t) -> String? { try? processName(of: pid) }

    private static func processName(of pid: pid_t) throws(Errno) -> String? {
        do throws(Errno) { return try executable(of: pid).lastComponent?.string } catch where error != .noSuchProcess {
            return try kernelName(information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_comm)
        }
    }

    public func executable() throws(Errno) -> FilePath { try read { () throws(Errno) in try Self.executable(of: pid) } }

    public static func executable(of token: audit_token_t) throws(Errno) -> FilePath {
        var token = token
        return try executable { path, capacity in unsafe proc_pidpath_audittoken(&token, &path, capacity) }
    }

    public func workingDirectory() throws(Errno) -> FilePath {
        let directory = try read { () throws(Errno) -> proc_vnodepathinfo in try information(of: pid, PROC_PIDVNODEPATHINFO) }.pvi_cdir
        return try Errno.require(Self.path(of: directory), or: .noSuchFileOrDirectory)
    }

    private static func path(of node: borrowing vnode_info_path) throws(Errno) -> FilePath? {
        try withUnsafeBytes(of: node.vip_path) { bytes throws(Errno) in
            try unsafe Errno.require(bytes.contains(0), .fileNameTooLong)
            let name = try unsafe Errno.require(bytes.bindMemory(to: CChar.self).baseAddress, or: .ioError)
            return unsafe name.pointee == 0 ? nil : FilePath(platformString: name)
        }
    }

    public func controllingTerminal() throws(Errno) -> String? { try Self.terminalName(of: requireLive().terminal) }

    public func architecture() throws(Errno) -> String? {
        let architecture = try read { () throws(Errno) -> proc_archinfo in try information(of: pid, PROC_PIDARCHINFO) }
        return unsafe macho_arch_name_for_cpu_type(architecture.p_cputype, architecture.p_cpusubtype).map { (name: UnsafePointer<CChar>) -> String in unsafe String(cString: name) }
    }

    static func terminalName(of device: dev_t) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXNAMLEN) + 1) { name in
            unsafe name.initialize(repeating: 0)
            return device == -1 ? nil : unsafe devname_r(device, S_IFCHR, name.baseAddress, Int32(name.count)).map { name in unsafe String(cString: name) }
        }
    }

    private static func executable(of pid: pid_t) throws(Errno) -> FilePath {
        try Errno.require(pid > 0, .noSuchProcess)
        return try executable { path, capacity in unsafe proc_pidpath(pid, &path, capacity) }
    }

    private static func executable(_ query: (inout [CChar], UInt32) -> Int32) throws(Errno) -> FilePath {
        try FilePath(capacity: 4 * Int(MAXPATHLEN)) { path, capacity in
            errno = ENOENT
            let length = query(&path, UInt32(capacity))
            return length > 0 ? length : -1
        }
    }

    // --- [RESOURCES]

    public func listeningPorts() throws(Errno) -> [in_port_t] {
        let ports = try descriptors(of: PROX_FDTYPE_SOCKET, reading: PROC_PIDFDSOCKETINFO, record: socket_fdinfo()) { _, socket -> in_port_t? in
            switch Int(socket.psi.soi_kind) {
            case SOCKINFO_TCP:
                let connection = unsafe socket.psi.soi_proto.pri_tcp
                return connection.tcpsi_state == TSI_S_LISTEN ? in_port_t(bigEndian: in_port_t(truncatingIfNeeded: connection.tcpsi_ini.insi_lport)) : nil
            default: return nil
            }
        }
        return Set(ports).sorted()
    }

    public func openFiles() throws(Errno) -> [OpenFile] {
        try descriptors(of: PROX_FDTYPE_VNODE, reading: PROC_PIDFDVNODEPATHINFO, record: vnode_fdinfowithpath()) { descriptor, file throws(Errno) -> OpenFile? in
            let status = file.pvip.vip_vi.vi_stat
            return try OpenFile(
                descriptor: descriptor, path: Self.path(of: file.pvip), device: DeviceID(rawValue: dev_t(bitPattern: status.vst_dev)), inode: Inode(rawValue: status.vst_ino),
                mode: FileMode(rawValue: status.vst_mode), offset: file.pfi.fi_offset, size: status.vst_size)
        }
    }

    private func descriptors<Info, Value>(of type: Int32, reading flavor: Int32, record: Info, _ project: (Int32, borrowing Info) throws(Errno) -> Value?) throws(Errno) -> [Value] {
        try read { () throws(Errno) in
            let files = try fileDescriptors(of: pid).lazy.filter { $0.proc_fdtype == UInt32(type) }
            return try files.map { file throws(Errno) -> Value? in
                var info = record
                do throws(Errno) {
                    try withUnsafeMutableBytes(of: &info) { buffer throws(Errno) in
                        let bytes = try processByteCount { unsafe proc_pidfdinfo(pid, file.proc_fd, flavor, buffer.baseAddress, Int32(buffer.count)) }
                        try Errno.require(Int(bytes) == buffer.count, .ioError)
                    }
                } catch .badFileDescriptor { return nil } catch .notSocket where flavor == PROC_PIDFDSOCKETINFO { return nil }
                return try project(file.proc_fd, info)
            }.compactMap(\.self)
        }
    }

    public func workQueue() throws(Errno) -> proc_workqueueinfo? {
        try read { () throws(Errno) in do throws(Errno) { return try information(of: pid, PROC_PIDWORKQUEUEINFO, as: proc_workqueueinfo.self) } catch .noSuchProcess { return nil } }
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
        let flags = try read { () throws(Errno) in try information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_flags }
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
        try read(mapping: ProcessError.system) { () throws(ProcessError) in
            var token = audit_token_t()
            let words = MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size
            var count = mach_msg_type_number_t(words)
            func copyToken(from name: mach_port_name_t) -> kern_return_t {
                withUnsafeMutablePointer(to: &token) { pointer in
                    unsafe pointer.withMemoryRebound(to: integer_t.self, capacity: words) { buffer in unsafe task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), buffer, &count) }
                }
            }
            func copyRemoteToken() throws(ProcessError) -> kern_return_t {
                var name = mach_port_name_t()
                let acquired = unsafe task_name_for_pid(mach_task_self_, pid, &name)
                try ProcessError.require(acquired == KERN_SUCCESS, .mach(MachStatus(acquired)))
                return Mach.Port<Mach.SendRight>(name: name).withBorrowedName(body: copyToken)
            }
            let copied = pid == getpid() ? unsafe copyToken(from: mach_task_self_) : try copyRemoteToken()
            try ProcessError.require(copied == KERN_SUCCESS, .mach(MachStatus(copied)))
            try ProcessError.require(Int(count) == words, .system(.ioError))
            return token
        }
    }

    public func auditSessionID() throws(ProcessError) -> au_asid_t { audit_token_to_asid(try auditToken()) }

    public func signal(_ signal: Signal) throws(ProcessError) { try self.signal(signal.rawValue) }

    public func signal(_ signal: Int32) throws(ProcessError) {
        var token = try auditToken()
        try ProcessError.catching(checkPOSIX(unsafe proc_signal_with_audittoken(&token, signal)), as: ProcessError.system)
    }

    @discardableResult public func requestTermination() throws(ProcessError) -> Signal {
        var token = try auditToken()
        var signal: Int32 = 0
        try ProcessError.catching(checkPOSIX(unsafe proc_terminate_with_audittoken(&token, &signal)), as: ProcessError.system)
        return Signal(rawValue: signal)
    }
}
