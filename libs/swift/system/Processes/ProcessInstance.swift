internal import Algorithms
internal import CDarwin.Responsibility
internal import Concurrency
public import Darwin
internal import Encoding
public import Files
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

    public enum Termination: Hashable, Sendable {
        case request
        case force
        case signal(Signal)
    }

    public enum Scope: Sendable {
        public enum Credentials: Sendable {
            case real
            case effective
            case both

            fileprivate func entries(for user: uid_t) throws(Errno) -> [ProcessInstance] {
                let selector = self == .real ? KERN_PROC_RUID : KERN_PROC_UID
                let required = self == .both ? user : nil
                return try unsafe ProcessInstance.entries(selector, Int32(bitPattern: user)).compactMap { entry in unsafe Record(entry).running(as: required) }
            }
        }

        case all
        case system
        case user(uid_t = geteuid(), matching: Credentials = .both)
        case session(of: ProcessInstance)
        case terminal(dev_t)
        case children(of: ProcessInstance)
        case group(of: ProcessInstance)
        case opening(FilePath, isVolume: Bool = false, countingWatchers: Bool = true)
    }

    public enum Presence: Equatable, Sendable {
        case running
        case zombie
        case absent
        case replaced

        public var hasExited: Bool { self != .running }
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

    func running(as user: uid_t? = nil) -> ProcessInstance? { instance.pid > 0 && !hasEnded && (user.map { user in self.user == (user, user) } ?? true) ? instance : nil }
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

    public init(_ token: audit_token_t) throws(Errno) {
        try self.init(of: token.pid)
        try read { () throws(Errno) in _ = try token.executable() }
    }

    init(_ process: proc_bsdinfo) { self.init(pid: pid_t(bitPattern: process.pbi_pid), started: process.pbi_start_tvsec * USEC_PER_SEC + process.pbi_start_tvusec) }

    public static func current() throws(Errno) -> Self { try Self(of: getpid()) }

    static func record(of pid: pid_t, includingEnded: Bool = false) throws(Errno) -> Record {
        let record = try Errno.require(entry(of: pid), or: .noSuchProcess)
        try Errno.require(record.instance.pid == pid && (includingEnded || !record.hasEnded), .noSuchProcess)
        return record
    }

    private static func entry(of pid: pid_t) throws(Errno) -> Record? {
        do throws(Errno) { return try Record(information(of: pid, PROC_PIDTBSDINFO, as: proc_bsdinfo.self, argument: 1)) } catch .notPermitted {
            return try unsafe entries(KERN_PROC_PID, pid).first.map { (entry: kinfo_proc) -> Record in unsafe Record(entry) }
        }
    }

    // --- [LIVENESS]

    public var hasExited: Bool { (try? presence().hasExited) ?? false }

    public func presence() throws(Errno) -> Presence {
        do throws(Errno) {
            let record = try Self.record(of: pid, includingEnded: true)
            return record.instance != self ? .replaced : record.hasEnded ? .zombie : .running
        } catch .noSuchProcess { return .absent }
    }

    package func read<Value>(_ body: () throws(Errno) -> Value) throws(Errno) -> Value { try read(mapping: { $0 }, body) }

    package func read<Value, Failure: Error>(mapping map: (Errno) -> Failure, _ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        try Failure.require(pid > 0, map(.noSuchProcess))
        let result = Result(catching: body)
        return switch (Result(catching: requireRunning), result) {
        case (.failure(.noSuchProcess), _): throw map(.noSuchProcess)
        case (_, .failure(let failure)): throw failure
        case (.failure(let failure), _): throw map(failure)
        case (.success, .success(let value)): value
        }
    }

    @discardableResult func requireRunning() throws(Errno) -> Record {
        let record = try Self.record(of: pid)
        try Errno.require(record.instance == self, .noSuchProcess)
        return record
    }

    func sample<Value>(_ body: () throws(Errno) -> (Value, proc_bsdinfo)) throws(Errno) -> Value {
        try Errno.require(pid > 0, .noSuchProcess)
        return switch Result(catching: body) {
        case .failure(let failure): throw hasExited ? .noSuchProcess : failure
        case .success(let (value, process)) where Record(process).running() == self: value
        case .success: throw .noSuchProcess
        }
    }

    // --- [ENUMERATION]

    public static func matching(name: String, in scope: Scope = .all) throws(ProcessError) -> [Self] {
        try ProcessError.catching { try present(all(in: scope)) { instance throws(Errno) in try instance.name() == name ? instance : nil } }
    }

    public static func all(in scope: Scope = .all, executing matches: ((FilePath) -> Bool)? = nil) throws(Errno) -> [Self] {
        switch matches {
        case let matches?: try programs(in: scope, executing: matches).map(\.process)
        case nil:
            switch scope {
            case .all: try unsafe entries(KERN_PROC_ALL, 0).compactMap { entry in unsafe Record(entry).running() }
            case .system: try all(in: .user(0, matching: .effective))
            case .user(let user, let credentials): try credentials.entries(for: user)
            case .terminal(let device): try unsafe entries(KERN_PROC_TTY, device).compactMap { entry in unsafe Record(entry).running() }
            case .session(let member):
                try member.read { () throws(Errno) in
                    let session = try fileCall { getsid(member.pid) }
                    return try present(all()) { process throws(Errno) in try process.read { () throws(Errno) in try fileCall { getsid(process.pid) } == session ? process : nil } }
                }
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
                    let members = try running(inGroup: fileCall { getpgid(member.pid) })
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
        }
    }

    package static func programs(in scope: Scope = .all, executing matches: (FilePath) -> Bool) throws(Errno) -> [(process: Self, program: FilePath, owner: uid_t)] {
        try present(all(in: scope)) { instance throws(Errno) in
            do throws(Errno) {
                let program = try executable(of: instance.pid)
                return try matches(program) ? (instance, program, instance.requireRunning().user.effective) : nil
            } catch .noSuchFileOrDirectory { return nil }
        }
    }

    static func listed(_ pids: () throws(Errno) -> [pid_t]) throws(Errno) -> [Self] {
        let found = try present(pids().lazy.filter { $0 > 0 }.uniqued()) { pid throws(Errno) in try Self(of: pid) }
        let remaining = Set(found.isEmpty ? [] : try pids())
        return try present(found.lazy.filter { remaining.contains($0.pid) }) { instance throws(Errno) in try instance.requireRunning().instance }
    }

    static func running(inGroup group: pid_t) throws(Errno) -> [Self] {
        try unsafe entries(KERN_PROC_PGRP, group).compactMap { entry in unsafe entry.kp_eproc.e_pgid == group ? Record(entry).running() : nil }
    }

    private static func present<Element, Value>(_ elements: some Sequence<Element>, _ read: (Element) throws(Errno) -> Value?) throws(Errno) -> [Value] {
        try elements.map { element throws(Errno) -> Value? in do throws(Errno) { return try read(element) } catch .noSuchProcess { return nil } }.compactMap(\.self)
    }

    private static func entries(_ selector: Int32, _ id: Int32) throws(Errno) -> [kinfo_proc] {
        try unsafe listKernel(of: kinfo_proc.self) { buffer, size throws(Errno) in
            do throws(Errno) { return try unsafe controlBytes([CTL_KERN, KERN_PROC, selector, id], into: buffer, size: size) } catch where error == .noMemory && size > 0 { return size }
        }
    }

    // --- [EXECUTION]

    public func name() throws(Errno) -> String? { try read { () throws(Errno) in try Self.processName(of: pid) } }

    public static func processName(of pid: pid_t) throws(Errno) -> String? {
        do throws(Errno) { return try executable(of: pid).lastComponent?.string } catch where error != .noSuchProcess {
            return try kernelName(information(of: pid, PROC_PIDT_SHORTBSDINFO, as: proc_bsdshortinfo.self).pbsi_comm)
        }
    }

    public func executable() throws(Errno) -> FilePath { try read { () throws(Errno) in try Self.executable(of: pid) } }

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

    public func effectiveUID() throws(Errno) -> uid_t { try requireRunning().user.effective }

    public func controllingTerminal() throws(Errno) -> String? { try Self.terminalName(of: requireRunning().terminal) }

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
        return try executablePath { path, capacity in unsafe proc_pidpath(pid, &path, capacity) }
    }

    // --- [RESOURCES]

    public func listeningPorts() throws(Errno) -> [in_port_t] {
        let ports = try descriptors(of: PROX_FDTYPE_SOCKET, reading: PROC_PIDFDSOCKETINFO, record: socket_fdinfo()) { _, socket -> in_port_t? in
            let tcp = Int(socket.psi.soi_kind) == SOCKINFO_TCP ? unsafe socket.psi.soi_proto.pri_tcp : nil
            return tcp.flatMap { connection in connection.tcpsi_state == TSI_S_LISTEN ? in_port_t(bigEndian: in_port_t(truncatingIfNeeded: connection.tcpsi_ini.insi_lport)) : nil }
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
        try read { () throws(Errno) in
            let process: proc_bsdinfo = try information(of: pid, PROC_PIDTBSDINFO)
            try Errno.require(Record(process).running() == self, .noSuchProcess)
            try Errno.require(pid == getpid() || pid_t(bitPattern: process.pbi_ppid) == getpid(), .notPermitted)
            _ = try fileCall { setpriority(PRIO_DARWIN_PROCESS, id_t(pid), isBackground ? PRIO_DARWIN_BG : 0) }
        }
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

    // --- [CONTROL]

    public func auditToken() throws(ProcessError) -> audit_token_t { try read(mapping: ProcessError.system) { () throws(ProcessError) in try audit_token_t(ofTask: pid) } }

    public func signal(_ signal: Signal) throws(ProcessError) { try requestTermination(.signal(signal)) }

    @discardableResult public func requestTermination(_ manner: Termination = .request) throws(ProcessError) -> Signal {
        let token = try auditToken()
        return try ProcessError.catching(token.requestTermination(manner), as: ProcessError.system)
    }

    // --- [RESPONSIBILITY]

    public func responsible() throws(Errno) -> Self {
        try read { () throws(Errno) in
            let owner = try Self.responsible(for: pid)
            return try owner == pid ? self : Self(of: owner)
        }
    }

    public static func responsible(for pid: pid_t) throws(Errno) -> pid_t {
        try Errno.require(pid > 0, .noSuchProcess)
        let responsible = responsiblePID(for: pid)
        let failure = errno
        try Errno.require(responsible > 0, failure == 0 ? .noSuchProcess : Errno(rawValue: failure))
        return responsible
    }

    public static func disclaimResponsibility() throws(Errno) {
        let pid = getpid()
        switch try responsible(for: pid) {
        case pid: return
        default:
            let executable = try current().executable()
            var attributes: posix_spawnattr_t?
            try checkPOSIX(unsafe posix_spawnattr_init(&attributes))
            defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
            try unsafe disclaimResponsibility(in: &attributes)
            try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)))
            try checkPOSIX(unsafe executable.withPlatformString { name in unsafe posix_spawn(nil, name, nil, &attributes, CommandLine.unsafeArgv, environ) })
        }
    }

    static func disclaimResponsibility(in attributes: inout posix_spawnattr_t?) throws(Errno) { try checkPOSIX(unsafe posix_spawnattr_setdisclaim(&attributes, 1)) }

    // --- [SAMPLES]

    public static let sampleSuffix: FilePath.Component = ".sample.txt"

    public var samplesDirectory: URL { URL.temporaryDirectory.appending(components: "sample", rawValue, directoryHint: .isDirectory) }

    func sampleArguments(for duration: Duration, every interval: Duration, fullPaths: Bool) throws(ProcessError) -> [String] {
        let (whole, remainder) = duration.attoseconds.quotientAndRemainder(dividingBy: Duration.seconds(1).attoseconds)
        let seconds = try ProcessError.require(Int32(exactly: max(1, whole + (remainder > 0 ? 1 : 0))), or: .system(.overflow))
        let milliseconds = try ProcessError.require(Int32(exactly: max(1, interval.attoseconds / Duration.milliseconds(1).attoseconds)), or: .system(.overflow))
        return [String(pid), String(seconds), String(milliseconds), "-mayDie"] + (fullPaths ? ["-fullPaths"] : [])
    }

    public func sample(
        for duration: Duration = .seconds(1), every interval: Duration = .milliseconds(1), in directory: URL? = nil, fullPaths: Bool = false, within timeout: Duration? = nil,
        clock: some Clock<Duration> = SuspendingClock(), using tool: Executable = .name("sample"), suffix: FilePath.Component = sampleSuffix
    ) async throws(ProcessError) -> URL {
        try ProcessError.checkCancellation()
        let options = try sampleArguments(for: duration, every: interval, fullPaths: fullPaths)
        let folder = directory ?? samplesDirectory
        _ = try ProcessError.catching(requireRunning)
        return try await folder.withTemporaryDirectory { stage async throws(ProcessError) -> URL in
            try await ProcessError.catching {
                let name = stage.lastPathComponent
                let report = folder.appending(component: name + suffix.string, directoryHint: .notDirectory)
                let destination = try report.localPath
                let partial = try stage.appending(component: name, directoryHint: .notDirectory).localPath
                let arguments = Arguments(options + ["-file", partial.string])
                let command = Configuration(executable: tool, arguments: arguments, platformOptions: .session(shutDownWithin: .zero))
                try requireRunning()
                try await command.output(.discarded, within: timeout, clock: clock)
                let written = try FileError.catching(at: partial) { try partial.stat(followTargetSymlink: false) }
                try FileError.require(written.type == .regular && written.size > 0, .system(.ioError, at: partial))
                try Errno.require(presence() != .replaced, .noSuchProcess)
                try ProcessError.checkCancellation()
                try FileError.catching(at: destination) { try partial.rename(to: destination, options: .exclusive) }
                return report
            }
        }
    }

    public func samples(since earliest: Date = .distantPast, in directory: URL? = nil, suffix: FilePath.Component = sampleSuffix) throws(FileError) -> [URL] {
        try Self.samples(since: earliest, in: directory ?? samplesDirectory, among: nil, suffix: suffix)
    }

    static func samples(since earliest: Date, in directory: URL, among files: [URL]?, suffix: FilePath.Component = sampleSuffix) throws(FileError) -> [URL] {
        let entries = directory.entries(among: files) { file in file.lastPathComponent.hasSuffix(suffix.string) }
        let written = try entries.mapCollectingErrors { file, status throws(FileError) in (file: file, stat: try status.get()) }
        return written.compactMap { file, stat in stat.flatMap { stat in stat.type == .regular && stat.modificationDate >= earliest ? (file: file, at: stat.modified) : nil } }.sorted {
            first, second in (first.at, first.file.lastPathComponent) > (second.at, second.file.lastPathComponent)
        }.map(\.file)
    }
}
