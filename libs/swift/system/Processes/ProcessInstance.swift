import AppKit
package import Darwin
package import Encoding
package import Foundation
package import LightweightCodeRequirements
import SPI.Quarantine
package import Security
package import Subprocess
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct ProcessInstance: Codable, Hashable, Sendable {
    package let pid: pid_t
    package let started: UInt64
}

extension ProcessInstance: RawRepresentable, CustomStringConvertible {
    package var rawValue: String { "\(pid)@\(started)" }
    package var description: String { rawValue }

    package init?(rawValue: String) {
        let parts = rawValue.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let pid = pid_t(parts[0]), let started = UInt64(parts[1]) else { return nil }
        self.init(pid: pid, started: started)
    }
}

package enum ProcessStatus: String, Encodable, Sendable {
    case running
    case runnable
    case throttled
    case uninterruptible
    case sleeping
    case stopped
    case traced
}

package struct MainThread: Sendable {
    package let state: ProcessStatus
    let time: Duration
    let at: SuspendingClock.Instant
}

package struct SigningInformation: Sendable {
    package let identifier: String
    package let teamIdentifier: String?
    package let flags: SecCodeSignatureFlags
    package let entitlements: [String: JSONValue]
    package let cdHashes: [Data]
    package let unique: Data
    package let stapledNotarizationTicket: Data?
}

package struct SocketPeer: Sendable {
    package let auditToken: audit_token_t
    package let effectivePID: pid_t
    package let effectiveUUID: UUID
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func information<Info: BitwiseCopyable>(of process: pid_t, _ flavor: Int32, _ empty: Info, argument: UInt64 = 0) throws(Errno) -> Info {
    var info = empty
    let size = Int32(MemoryLayout<Info>.size)
    guard unsafe proc_pidinfo(process, flavor, argument, &info, size) == size else { throw Errno(rawValue: errno) }
    return info
}

private func refusal(of subject: String, _ status: OSStatus, _ error: CFError?) -> ProcessFailure {
    ProcessFailure(subject: subject, reason: .security(ProcessFailure.Status(security: status), error.map { (error: CFError) -> NSError in error as NSError }))
}

private func decode(entitlements: Any?, of subject: String) throws(ProcessFailure) -> [String: JSONValue] {
    do {
        return try PropertyListDecoder().decode([String: JSONValue].self, from: PropertyListSerialization.data(fromPropertyList: entitlements ?? [String: Any](), format: .binary, options: 0))
    } catch {
        throw ProcessFailure(subject: subject, error)
    }
}

extension ProcessInstance {
    // --- [IDENTITY]

    package init(of pid: pid_t) throws(Errno) {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var process = unsafe kinfo_proc()
        var size = unsafe MemoryLayout<kinfo_proc>.stride
        guard unsafe sysctl(&name, u_int(name.count), &process, &size, nil, 0) == 0 else { throw Errno(rawValue: errno) }
        let (status, start) = unsafe (process.kp_proc.p_stat, process.kp_proc.p_starttime)
        guard size > 0, Int32(status) != SZOMB else { throw .noSuchProcess }
        self.init(pid: pid, started: UInt64(start.tv_sec) * USEC_PER_SEC + UInt64(start.tv_usec))
    }

    init(_ process: proc_bsdinfo) {
        self.init(pid: pid_t(bitPattern: process.pbi_pid), started: process.pbi_start_tvsec * USEC_PER_SEC + process.pbi_start_tvusec)
    }

    func bsdInfo() throws(Errno) -> proc_bsdinfo {
        let process = try information(of: pid, PROC_PIDTBSDINFO, proc_bsdinfo())
        guard Self(process) == self else { throw .noSuchProcess }
        return process
    }

    package var hasExited: Bool { Result(catching: { () throws(Errno) in try Self(of: pid) }) != .success(self) }

    func verified<Value>(_ read: () throws(Errno) -> Value) throws(Errno) -> Value {
        let value = Result(catching: read)
        guard !hasExited else { throw .noSuchProcess }
        return try value.get()
    }

    package static func current() throws(ProcessFailure) -> Self {
        let pid: pid_t = getpid()
        do throws(Errno) { return try Self(of: pid) } catch { throw ProcessFailure(subject: String(pid), reason: .system(error)) }
    }

    package static func name(of pid: pid_t) -> String? {
        if let localized = NSRunningApplication(processIdentifier: pid)?.localizedName { return localized }
        var name = [CChar](repeating: 0, count: MemoryLayout.size(ofValue: proc_bsdinfo().pbi_name))
        let length = unsafe proc_name(pid, &name, UInt32(name.count))
        return length > 0 ? String(decoding: name.prefix(Int(length)).map { byte in UInt8(bitPattern: byte) }, as: UTF8.self) : nil
    }

    private static func listed(_ filter: Int32 = PROC_ALL_PIDS, of id: UInt32 = 0) throws(Errno) -> [pid_t] {
        let capacity = proc_listpids(UInt32(filter), id, nil, 0)
        guard capacity > 0 else { throw Errno(rawValue: errno) }
        let listed = unsafe [pid_t](unsafeUninitializedCapacity: Int(capacity) / MemoryLayout<pid_t>.size) { buffer, count in
            errno = 0
            count = Int(unsafe proc_listpids(UInt32(filter), id, buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.size))) / MemoryLayout<pid_t>.size
        }
        guard errno == 0 else { throw Errno(rawValue: errno) }
        return listed
    }

    package static func all(executing matching: (FilePath) -> Bool) throws(Errno) -> [Self] {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return try listed().map { pid throws(Errno) -> Self? in
            guard unsafe proc_pidpath(pid, &path, UInt32(path.count)) > 0, matching(FilePath(platformString: path)) else { return nil }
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
        try verified { () throws(Errno) -> FilePath in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard unsafe proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { throw Errno(rawValue: errno) }
            return FilePath(platformString: path)
        }
    }

    package static func executable(of token: audit_token_t) throws(Errno) -> FilePath {
        var token = token
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard unsafe proc_pidpath_audittoken(&token, &path, UInt32(path.count)) > 0 else { throw Errno(rawValue: errno) }
        return FilePath(platformString: path)
    }

    // --- [EXECUTION]

    package func arguments() throws(Errno) -> (arguments: [String], environment: [Environment.Key: String]?) {
        let (argumentCount, area): (Int, [UInt8]) = try verified { () throws(Errno) -> (Int, [UInt8]) in
            var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            var size: Int = sysconf(_SC_ARG_MAX)
            let area = unsafe [UInt8](unsafeUninitializedCapacity: size) { buffer, written in
                written = unsafe sysctl(&name, u_int(name.count), buffer.baseAddress, &size, nil, 0) == 0 ? size : 0
            }
            guard let argumentCount = area.span.bytes.loadUnaligned(fromByteOffset: 0, as: Int32.self) else { throw Errno(rawValue: errno) }
            return (Int(argumentCount), area)
        }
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
        return (strings.prefix(argumentCount).map { (argument: ArraySlice<UInt8>) -> String in String(decoding: argument, as: UTF8.self) }, environment)
    }

    package func workingDirectory() throws(Errno) -> FilePath {
        let directory = try verified { () throws(Errno) -> proc_vnodepathinfo in try information(of: pid, PROC_PIDVNODEPATHINFO, proc_vnodepathinfo()) }.pvi_cdir.vip_path
        return withUnsafePointer(to: directory) { path in
            unsafe path.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: directory)) { path in unsafe FilePath(platformString: path) }
        }
    }

    package func architecture() throws(Errno) -> proc_archinfo {
        try verified { () throws(Errno) -> proc_archinfo in try information(of: pid, PROC_PIDARCHINFO, proc_archinfo()) }
    }

    // --- [RELATIONS]

    package func children() throws(Errno) -> [Self] {
        try verified { () throws(Errno) -> [Self] in try Self.instances(PROC_PPID_ONLY, of: UInt32(bitPattern: pid)) }
    }

    package func processGroup() throws(Errno) -> [Self] {
        let group: UInt32 = try verified { () throws(Errno) -> UInt32 in try information(of: pid, PROC_PIDT_SHORTBSDINFO, proc_bsdshortinfo()).pbsi_pgid }
        return try Self.instances(PROC_PGRP_ONLY, of: group)
    }

    private static func instances(_ filter: Int32, of id: UInt32) throws(Errno) -> [Self] {
        try listed(filter, of: id).map { (pid: pid_t) throws(Errno) -> Self? in
            do throws(Errno) { return try Self(of: pid) } catch  where error == .noSuchProcess { return nil }
        }
        .compactMap(\.self)
    }

    // --- [POLICY]

    package func background() throws(Errno) -> (requested: Bool, enforced: Bool) {
        let flags: UInt32 = try verified { () throws(Errno) -> UInt32 in try information(of: pid, PROC_PIDT_SHORTBSDINFO, proc_bsdshortinfo()).pbsi_flags }
        return (flags & UInt32(PROC_FLAG_DARWINBG) != 0, flags & UInt32(PROC_FLAG_EXT_DARWINBG) != 0)
    }

    package func setBackground(_ background: Bool) throws(Errno) {
        guard !hasExited else { throw .noSuchProcess }
        guard setpriority(PRIO_DARWIN_PROCESS, id_t(pid), background ? PRIO_DARWIN_BG : 0) == 0 else { throw Errno(rawValue: errno) }
    }

    package func securityConfiguration() throws(Errno) -> os_security_config_t {
        try verified { () throws(Errno) -> os_security_config_t in
            var configuration = os_security_config_t()
            guard unsafe os_security_config_get_for_proc(pid, &configuration) == 0 else { throw Errno(rawValue: errno) }
            return configuration
        }
    }

    package static func raiseOpenFileLimit() throws(Errno) -> Int {
        var limit = rlimit()
        guard unsafe getrlimit(RLIMIT_NOFILE, &limit) == 0 else { throw Errno(rawValue: errno) }
        limit.rlim_cur = limit.rlim_max
        guard unsafe setrlimit(RLIMIT_NOFILE, &limit) == 0 else { throw Errno(rawValue: errno) }
        return Int(getdtablesize())
    }

    // --- [RESPONSIBILITY]

    package static func responsible(for pid: pid_t) throws(Errno) -> pid_t {
        let responsible = responsibility_get_pid_responsible_for_pid(pid)
        guard responsible > 0 else { throw Errno(rawValue: errno) }
        return responsible
    }

    package static func disclaimResponsibility() throws(Errno) {
        let process: pid_t = getpid()
        guard try responsible(for: process) != process else { return }
        let executable = try Self(of: process).executable()
        var attributes: posix_spawnattr_t?
        let initialized = unsafe posix_spawnattr_init(&attributes)
        guard initialized == 0 else { throw Errno(rawValue: initialized) }
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
        let disclaimed = unsafe responsibility_spawnattrs_setdisclaim(&attributes, true)
        guard disclaimed == 0 else { throw Errno(rawValue: disclaimed) }
        let flagged = unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC))
        guard flagged == 0 else { throw Errno(rawValue: flagged) }
        let spawned = unsafe executable.withPlatformString { path in unsafe posix_spawn(nil, path, nil, &attributes, CommandLine.unsafeArgv, environ) }
        throw Errno(rawValue: spawned)
    }

    // --- [KERNEL_TOKEN]

    package init(auditToken token: audit_token_t) throws(Errno) {
        try self.init(of: audit_token_to_pid(token))
        _ = try Self.executable(of: token)
    }

    private func auditToken() throws(Errno) -> audit_token_t {
        var name = mach_port_name_t()
        guard unsafe task_name_for_pid(mach_task_self_, pid, &name) == KERN_SUCCESS else {
            _ = try bsdInfo()
            throw .notPermitted
        }
        let port = Mach.Port<Mach.SendRight>(name: name)
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let read = port.withBorrowedName { name in
            withUnsafeMutablePointer(to: &token) { token in
                unsafe token.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { words in unsafe task_info(name, task_flavor_t(TASK_AUDIT_TOKEN), words, &count) }
            }
        }
        _ = try bsdInfo()
        guard read == KERN_SUCCESS else { throw .notPermitted }
        return token
    }

    package func signal(_ signal: Int32) throws(Errno) {
        var token = try auditToken()
        let status = unsafe proc_signal_with_audittoken(&token, signal)
        guard status == 0 else { throw Errno(rawValue: status) }
    }

    package func listeningPorts() throws(Errno) -> [in_port_t] {
        let capacity = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard capacity > 0 else { throw Errno(rawValue: errno) }
        let descriptors = unsafe [proc_fdinfo](unsafeUninitializedCapacity: Int(capacity) / MemoryLayout<proc_fdinfo>.stride) { buffer, count in
            count = Int(max(unsafe proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count * MemoryLayout<proc_fdinfo>.stride)), 0)) / MemoryLayout<proc_fdinfo>.stride
        }
        let ports = descriptors.compactMap { descriptor -> in_port_t? in
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard descriptor.proc_fdtype == PROX_FDTYPE_SOCKET, unsafe proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size else { return nil }
            let tcp = unsafe socket.psi.soi_proto.pri_tcp
            return socket.psi.soi_kind == SOCKINFO_TCP && tcp.tcpsi_state == TSI_S_LISTEN ? in_port_t(bigEndian: in_port_t(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)) : nil
        }
        _ = try bsdInfo()
        return Set(ports).sorted()
    }

    // --- [CODE_SIGNATURE]

    package static func signingInformation(of executable: FilePath) throws(ProcessFailure) -> SigningInformation? {
        try SigningInformation(staticCode(at: executable), subject: executable.string)
    }

    package static func checkValidity(of executable: FilePath) throws(ProcessFailure) {
        let code: SecStaticCode = try staticCode(at: executable)
        var error: Unmanaged<CFError>?
        let status: OSStatus = unsafe SecStaticCodeCheckValidityWithErrors(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), nil, &error)
        guard status == errSecSuccess else { throw refusal(of: executable.string, status, unsafe error?.takeRetainedValue()) }
    }

    package static func code(at executable: FilePath, satisfies requirement: OnDiskCodeRequirement) throws(ProcessFailure) -> Bool {
        let code: SecStaticCode = try staticCode(at: executable)
        let result: ValidationResult = SecStaticCodeCheckValidityWithOnDiskRequirement(code: code, flags: SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode), requirement: requirement)
        return try matched(result, of: executable.string)
    }

    package static func all(satisfying requirement: ProcessCodeRequirement) throws(ProcessFailure) -> [Self] {
        let user: uid_t = getuid()
        let candidates: [Self]
        do throws(Errno) { candidates = try instances(PROC_UID_ONLY, of: user) } catch { throw ProcessFailure(subject: String(user), reason: .system(error)) }
        return try candidates.map { (instance: Self) throws(ProcessFailure) -> Self? in
            do throws(ProcessFailure) {
                return try instance.withTask { (task: SecTask) throws -> Bool in try SecTaskValidateForRequirement(task: task, requirement: requirement) } ? instance : nil
            } catch  where error.reason == .system(.noSuchProcess) {
                return nil
            }
        }
        .compactMap(\.self)
    }

    package func signingInformation() throws(ProcessFailure) -> SigningInformation? {
        let stored: SecStaticCode = try withCode { (running: SecCode) throws(ProcessFailure) -> SecStaticCode in
            var stored: SecStaticCode?
            let copied: OSStatus = unsafe SecCodeCopyStaticCode(running, [], &stored)
            guard let stored else { throw refusal(of: rawValue, copied, nil) }
            return stored
        }
        return try SigningInformation(stored, subject: rawValue)
    }

    package func runsInstalledCode() throws(ProcessFailure) -> Bool {
        try withCode { (running: SecCode) throws(ProcessFailure) -> Bool in
            var error: Unmanaged<CFError>?
            let status: OSStatus = unsafe SecCodeCheckValidityWithErrors(running, SecCSFlags(rawValue: kSecCSStrictValidate), nil, &error)
            let failure: CFError? = unsafe error?.takeRetainedValue()
            return switch status {
                case errSecSuccess: true
                case errSecCSStaticCodeChanged: false
                case let status: throw refusal(of: rawValue, status, failure)
            }
        }
    }

    package func satisfies(_ requirement: ProcessCodeRequirement) throws(ProcessFailure) -> Bool {
        let result: ValidationResult = try withCode { (running: SecCode) -> ValidationResult in
            SecCodeCheckValidityWithProcessRequirement(code: running, flags: SecCSFlags(rawValue: kSecCSStrictValidate), requirement: requirement)
        }
        return try Self.matched(result, of: rawValue)
    }

    package func satisfies(_ requirement: OnDiskCodeRequirement) throws(ProcessFailure) -> Bool {
        let result: ValidationResult = try withCode { (running: SecCode) -> ValidationResult in
            SecCodeCheckValidityWithOnDiskRequirement(code: running, flags: SecCSFlags(rawValue: kSecCSStrictValidate), requirement: requirement)
        }
        return try Self.matched(result, of: rawValue)
    }

    package func entitlements(_ keys: [String]) throws(ProcessFailure) -> [String: JSONValue] {
        let values: CFDictionary? = try withTask { (task: SecTask) throws -> CFDictionary? in
            var error: Unmanaged<CFError>?
            let values: CFDictionary? = unsafe SecTaskCopyValuesForEntitlements(task, keys as CFArray, &error)
            if let error = unsafe error?.takeRetainedValue() { throw error }
            return values
        }
        return try decode(entitlements: values, of: rawValue)
    }

    private static func staticCode(at executable: FilePath) throws(ProcessFailure) -> SecStaticCode {
        var code: SecStaticCode?
        let created: OSStatus = unsafe SecStaticCodeCreateWithPath(URL(filePath: executable.string) as CFURL, [], &code)
        guard let code else { throw refusal(of: executable.string, created, nil) }
        return code
    }

    private static func matched(_ result: ValidationResult, of subject: String) throws(ProcessFailure) -> Bool {
        guard result.signatureIsValid else { throw refusal(of: subject, result.failureReason, nil) }
        return result.requirementMatched
    }

    private func confirmed<Value>(_ read: () throws(ProcessFailure) -> Value) throws(ProcessFailure) -> Value {
        let value: Result<Value, ProcessFailure>
        do throws(Errno) { value = try verified { () -> Result<Value, ProcessFailure> in Result(catching: read) } } catch { throw ProcessFailure(subject: rawValue, reason: .system(error)) }
        return try value.get()
    }

    private func withCode<Value>(_ read: (SecCode) throws(ProcessFailure) -> Value) throws(ProcessFailure) -> Value {
        try confirmed { () throws(ProcessFailure) -> Value in
            var code: SecCode?
            let found: OSStatus =
                if pid == getpid() { unsafe SecCodeCopySelf([], &code) } else { unsafe SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) }
            guard let code else { throw refusal(of: rawValue, found, nil) }
            return try read(code)
        }
    }

    private func withTask<Value>(_ read: (SecTask) throws -> Value) throws(ProcessFailure) -> Value {
        try confirmed { () throws(ProcessFailure) -> Value in
            let task: SecTask?
            do throws(Errno) {
                task = if pid == getpid() { SecTaskCreateFromSelf(nil) } else { try SecTaskCreateWithAuditToken(nil, auditToken()) }
            } catch {
                throw ProcessFailure(subject: rawValue, reason: .system(error))
            }
            guard let task else { throw ProcessFailure(subject: rawValue, reason: .system(.noSuchProcess)) }
            do {
                return try read(task)
            } catch ConstraintError.taskIsNoLongerValid {
                throw ProcessFailure(subject: rawValue, reason: .system(.noSuchProcess))
            } catch {
                throw ProcessFailure(subject: rawValue, error)
            }
        }
    }

    // --- [PROFILE]

    private var reports: URL { URL.temporaryDirectory.appending(components: "sample", rawValue, directoryHint: .isDirectory) }

    package func samples(since earliest: Date) throws(ProcessFailure) -> [URL] {
        let written: [(report: URL, at: Date)]
        do {
            written = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey]).map { (report: URL) throws -> (report: URL, at: Date) in
                (report, try report.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast)
            }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            throw ProcessFailure(subject: reports.path(percentEncoded: false), error)
        }
        return written.filter { sample in sample.at >= earliest }.sorted { first, second in first.at > second.at }.map(\.report)
    }

    package func sample(for duration: Duration) async throws(ProcessFailure) -> URL {
        guard !hasExited else { throw ProcessFailure(subject: "sample", reason: .system(.noSuchProcess)) }
        let report: URL = reports.appending(component: "\(Date.now.formatted(.iso8601)).sample.txt")
        do { try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true) } catch { throw ProcessFailure(subject: reports.path(percentEncoded: false), error) }
        try await Configuration(executable: .name("sample"), arguments: [String(pid), String(Int((duration / .seconds(1)).rounded(.up))), "-mayDie", "-file", report.path(percentEncoded: false)])
            .run(input: .none, output: .discarded, error: .string(limit: 1 << 20)) { _ in }
        return report
    }
}

extension MainThread {
    package init(of instance: ProcessInstance) throws(Errno) {
        let thread = Result { () throws(Errno) in
            try information(of: instance.pid, PROC_PIDTHREADINFO, proc_threadinfo(), argument: information(of: instance.pid, PROC_PIDLISTTHREADS, UInt64.zero))
        }
        let process = try instance.bsdInfo()
        self.init(process, try thread.get(), at: .now)
    }

    init(_ process: proc_bsdinfo, _ thread: proc_threadinfo, at instant: SuspendingClock.Instant) {
        let traced: Bool = process.pbi_flags & UInt32(PROC_FLAG_TRACED) != 0
        let starved: Bool = process.pbi_flags & UInt32(PROC_FLAG_PA_THROTTLE | PROC_FLAG_PA_SUSP) != 0
        let state: ProcessStatus =
            switch (Int32(process.pbi_status), traced, starved, thread.pth_run_state) {
                case (SSTOP, true, _, _), (_, true, false, TH_STATE_STOPPED): .traced
                case (SSTOP, false, _, _), (_, false, false, TH_STATE_STOPPED): .stopped
                case (_, _, true, _): .throttled
                case (_, _, false, TH_STATE_UNINTERRUPTIBLE): .uninterruptible
                case (_, _, false, TH_STATE_RUNNING): .running
                case (_, _, false, _): .sleeping
            }
        self.init(state: state, time: .nanoseconds(thread.pth_user_time + thread.pth_system_time), at: instant)
    }

    package func status(since earlier: Self) -> ProcessStatus {
        switch (state, time - earlier.time) {
            case (.running, let ran) where ran * 2 < earlier.at.duration(to: at): .runnable
            case (.sleeping, let ran) where ran > .zero: .running
            case (let state, _): state
        }
    }
}

extension SigningInformation {
    init?(_ code: SecStaticCode, subject: String) throws(ProcessFailure) {
        var copied: CFDictionary?
        let status: OSStatus = unsafe SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSContentInformation), &copied)
        guard let information = copied as? [String: Any] else { throw refusal(of: subject, status, nil) }
        guard let identifier = information[kSecCodeInfoIdentifier as String] as? String, let flags = information[kSecCodeInfoFlags as String] as? UInt32,
            let cdHashes = information[kSecCodeInfoCdHashes as String] as? [Data], let unique = information[kSecCodeInfoUnique as String] as? Data
        else { return nil }
        try self.init(
            identifier: identifier,
            teamIdentifier: information[kSecCodeInfoTeamIdentifier as String] as? String,
            flags: SecCodeSignatureFlags(rawValue: flags),
            entitlements: decode(entitlements: information[kSecCodeInfoEntitlementsDict as String], of: subject),
            cdHashes: cdHashes,
            unique: unique,
            stapledNotarizationTicket: information[kSecCodeInfoStapledNotarizationTicket as String] as? Data,
        )
    }
}

extension SocketPeer {
    package init(of socket: FileDescriptor) throws(Errno) {
        try self.init(
            auditToken: Self.option(LOCAL_PEERTOKEN, of: socket, audit_token_t()),
            effectivePID: Self.option(LOCAL_PEEREPID, of: socket, pid_t.zero),
            effectiveUUID: UUID(uuid: Self.option(LOCAL_PEEREUUID, of: socket, UUID_NULL)),
        )
    }

    private static func option<Value: BitwiseCopyable>(_ name: Int32, of socket: FileDescriptor, _ empty: Value) throws(Errno) -> Value {
        var value = empty
        var size = socklen_t(MemoryLayout<Value>.size)
        guard unsafe getsockopt(socket.rawValue, SOL_LOCAL, name, &value, &size) == 0 else { throw Errno(rawValue: errno) }
        return value
    }
}
