import Darwin
package import Foundation
import SPI.Launchd
package import System
import XPC

// --- [MODELS] --------------------------------------------------------------------------

package struct LaunchdDomain: CustomStringConvertible, Equatable, Hashable, Sendable {
    package struct ServiceSummary: Equatable, Hashable, Sendable {
        package let label: String
        package let pid: pid_t?
        package let lastExitStatus: Int32
    }

    private enum Target: Equatable, Hashable, Sendable {
        case system
        case user(uid_t)
        case login(au_asid_t)
        case pid(pid_t)
        case gui(uid_t)
        case currentSession
    }

    private let target: Target

    package static let system = Self(target: .system)
    package static let currentSession = Self(target: .currentSession)
    package static var currentGUI: Self { Self(target: .gui(getuid())) }
    package static func user(_ uid: uid_t = getuid()) -> Self { Self(target: .user(uid)) }
    package static func login(_ asid: au_asid_t) -> Self { Self(target: .login(asid)) }
    package static func pid(_ pid: pid_t) -> Self { Self(target: .pid(pid)) }
    package static func gui(_ uid: uid_t) -> Self { Self(target: .gui(uid)) }

    package var description: String {
        switch target {
            case .system: "system"
            case .user(let uid): "user/\(uid)"
            case .login(let asid): "login/\(asid)"
            case .pid(let pid): "pid/\(pid)"
            case .gui(let uid): "gui/\(uid)"
            case .currentSession: getuid() == 0 ? "system" : "gui/\(getuid())"
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LaunchdDomain {
    // --- [CONSTANTS]

    private static let subsystemService: UInt64 = 2
    private static let subsystemDomain: UInt64 = 3
    private static let routineKickstart: UInt64 = 0x2be
    private static let routineBootstrap: UInt64 = 0x320
    private static let routineBootout: UInt64 = 0x321
    private static let routineEnable: UInt64 = 0x328
    private static let routineDisable: UInt64 = 0x329
    private static let routineKill: UInt64 = 0x32c
    private static let routineList: UInt64 = 0x32f
    private static let routineSetEnvironment: UInt64 = 0x333
    private static let routineGetEnvironment: UInt64 = 0x334

    // --- [MANAGEMENT]

    package static func isManaged(pid: pid_t = getpid()) -> Bool {
        _vproc_pid_is_managed(pid) != 0
    }

    @discardableResult
    package func kickstart(label: String, kill: Bool = false, suspended: Bool = false, unthrottle: Bool = false) throws(LaunchdFailure) -> pid_t? {
        let reply = try send(subsystem: Self.subsystemService, routine: Self.routineKickstart, subject: "\(description)/\(label)", label: label) { message in
            if kill { unsafe xpc_dictionary_set_bool(message, "kill", true) }
            if suspended { unsafe xpc_dictionary_set_bool(message, "suspended", true) }
            if unthrottle { unsafe xpc_dictionary_set_bool(message, "unthrottle", true) }
        }
        let spawned = unsafe xpc_dictionary_get_int64(reply, "pid")
        return spawned > 0 ? pid_t(exactly: spawned) : nil
    }

    package func bootstrap(paths: [FilePath]) throws(LaunchdFailure) {
        let reply = try send(subsystem: Self.subsystemDomain, routine: Self.routineBootstrap, subject: description) { message in
            let array = xpc_array_create(nil, 0)
            for path in paths { unsafe xpc_array_set_string(array, XPC_ARRAY_APPEND, path.string) }
            unsafe xpc_dictionary_set_value(message, "paths", array)
            unsafe xpc_dictionary_set_bool(message, "by-cli", true)
        }
        try Self.checkBatchReply(reply, key: "bootstrap-error", subject: description)
    }

    package func bootout(paths: [FilePath], wait: Bool = false) throws(LaunchdFailure) {
        let reply = try send(subsystem: Self.subsystemDomain, routine: Self.routineBootout, subject: description) { message in
            let array = xpc_array_create(nil, 0)
            for path in paths { unsafe xpc_array_set_string(array, XPC_ARRAY_APPEND, path.string) }
            unsafe xpc_dictionary_set_value(message, "paths", array)
            unsafe xpc_dictionary_set_bool(message, "by-cli", true)
            unsafe xpc_dictionary_set_bool(message, "wait", wait)
            unsafe xpc_dictionary_set_bool(message, "no-einprogress", !wait)
        }
        try Self.checkBatchReply(reply, key: "bootout-error", subject: description)
    }

    package func bootout(label: String, wait: Bool = false) throws(LaunchdFailure) {
        let subject = "\(description)/\(label)"
        let reply = try send(subsystem: Self.subsystemDomain, routine: Self.routineBootout, subject: subject, label: label) { message in
            unsafe xpc_dictionary_set_bool(message, "by-cli", true)
            unsafe xpc_dictionary_set_bool(message, "wait", wait)
            unsafe xpc_dictionary_set_bool(message, "no-einprogress", !wait)
        }
        try Self.checkBatchReply(reply, key: "bootout-error", subject: subject)
    }

    package func enable(label: String) throws(LaunchdFailure) {
        try setEnabled(true, label: label)
    }

    package func disable(label: String) throws(LaunchdFailure) {
        try setEnabled(false, label: label)
    }

    package func kill(label: String, signal: Int32) throws(LaunchdFailure) {
        _ = try send(subsystem: Self.subsystemDomain, routine: Self.routineKill, subject: "\(description)/\(label)", label: label) { message in
            unsafe xpc_dictionary_set_int64(message, "signal", Int64(signal))
        }
    }

    package func list() throws(LaunchdFailure) -> [ServiceSummary] {
        let reply = try send(subsystem: Self.subsystemDomain, routine: Self.routineList, subject: description)
        guard let services = unsafe xpc_dictionary_get_value(reply, "services"), unsafe xpc_get_type(services) == XPC_TYPE_DICTIONARY else { return [] }
        var summaries: [ServiceSummary] = []
        _ = unsafe xpc_dictionary_apply(services) { key, value in
            guard unsafe xpc_get_type(value) == XPC_TYPE_DICTIONARY else { return true }
            let label = unsafe String(cString: key)
            let rawPid = unsafe xpc_dictionary_get_int64(value, "pid")
            let status = Int32(truncatingIfNeeded: unsafe xpc_dictionary_get_int64(value, "status"))
            summaries.append(ServiceSummary(label: label, pid: rawPid > 0 ? pid_t(exactly: rawPid) : nil, lastExitStatus: status))
            return true
        }
        return summaries.sorted { first, second in first.label < second.label }
    }

    package func environment(_ key: String) throws(LaunchdFailure) -> String? {
        let reply = try send(subsystem: Self.subsystemDomain, routine: Self.routineGetEnvironment, subject: key) { message in
            unsafe xpc_dictionary_set_string(message, "envvar", key)
        }
        return unsafe xpc_dictionary_get_string(reply, "value").map { pointer in unsafe String(cString: pointer) }
    }

    package func setEnvironment(_ values: [String: String?]) throws(LaunchdFailure) {
        _ = try send(subsystem: Self.subsystemDomain, routine: Self.routineSetEnvironment, subject: description) { message in
            let envvars = xpc_dictionary_create(nil, nil, 0)
            for (key, value) in values {
                if let value {
                    unsafe xpc_dictionary_set_string(envvars, key, value)
                } else {
                    unsafe xpc_dictionary_set_value(envvars, key, xpc_null_create())
                }
            }
            unsafe xpc_dictionary_set_value(message, "envvars", envvars)
        }
    }

    // --- [TRANSPORT]

    private func setEnabled(_ enabled: Bool, label: String) throws(LaunchdFailure) {
        let routine = enabled ? Self.routineEnable : Self.routineDisable
        _ = try send(subsystem: Self.subsystemDomain, routine: routine, subject: "\(description)/\(label)") { message in
            let names = xpc_array_create(nil, 0)
            unsafe xpc_array_set_string(names, XPC_ARRAY_APPEND, label)
            unsafe xpc_dictionary_set_value(message, "names", names)
        }
    }

    private static func checkBatchReply(_ reply: xpc_object_t, key: String, subject: String) throws(LaunchdFailure) {
        if let errors = unsafe xpc_dictionary_get_value(reply, "errors"), unsafe xpc_get_type(errors) == XPC_TYPE_DICTIONARY {
            var first: (path: String, code: Int32)?
            _ = unsafe xpc_dictionary_apply(errors) { entry, value in
                let raw: Int64 =
                    if unsafe xpc_get_type(value) == XPC_TYPE_INT64 {
                        xpc_int64_get_value(value)
                    } else if unsafe xpc_get_type(value) == XPC_TYPE_UINT64 {
                        Int64(bitPattern: xpc_uint64_get_value(value))
                    } else {
                        0
                    }
                let code = Int32(truncatingIfNeeded: raw)
                if code != 0 {
                    first = (unsafe String(cString: entry), code)
                    return false
                }
                return true
            }
            if let first { throw LaunchdFailure(subject: first.path, xpcError: first.code) }
        }
        let status = Int32(truncatingIfNeeded: unsafe xpc_dictionary_get_int64(reply, key))
        if status != 0 { throw LaunchdFailure(subject: subject, xpcError: status) }
    }

    private static func bootstrapPort() -> mach_port_t {
        var port = mach_port_t(MACH_PORT_NULL)
        _ = unsafe task_get_special_port(mach_task_self_, task_special_port_t(TASK_BOOTSTRAP_PORT), &port)
        return port
    }

    private func makeRequest(port: mach_port_t, label: String?) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        switch target {
            case .system:
                unsafe xpc_dictionary_set_uint64(message, "type", 1)
                unsafe xpc_dictionary_set_uint64(message, "handle", 0)
            case .user(let uid):
                unsafe xpc_dictionary_set_uint64(message, "type", 2)
                unsafe xpc_dictionary_set_uint64(message, "handle", UInt64(uid))
            case .login(let asid):
                unsafe xpc_dictionary_set_uint64(message, "type", 3)
                unsafe xpc_dictionary_set_uint64(message, "handle", UInt64(bitPattern: Int64(asid)))
            case .pid(let pid):
                unsafe xpc_dictionary_set_uint64(message, "type", 5)
                unsafe xpc_dictionary_set_uint64(message, "handle", UInt64(bitPattern: Int64(pid)))
            case .gui(let uid):
                unsafe xpc_dictionary_set_uint64(message, "type", 8)
                unsafe xpc_dictionary_set_uint64(message, "handle", UInt64(uid))
            case .currentSession:
                if getuid() == 0 {
                    unsafe xpc_dictionary_set_uint64(message, "type", 1)
                    unsafe xpc_dictionary_set_uint64(message, "handle", 0)
                } else {
                    unsafe xpc_dictionary_set_uint64(message, "type", 7)
                    unsafe xpc_dictionary_set_uint64(message, "handle", 0)
                    unsafe xpc_dictionary_set_mach_send(message, "domain-port", port)
                    unsafe xpc_dictionary_set_bool(message, "legacy", true)
                }
        }
        if let label { unsafe xpc_dictionary_set_string(message, "name", label) }
        return message
    }

    private func send(
        subsystem: UInt64,
        routine: UInt64,
        subject: String,
        label: String? = nil,
        configure: (xpc_object_t) -> Void = { _ in },
    ) throws(LaunchdFailure) -> xpc_object_t {
        let port = Self.bootstrapPort()
        guard port != mach_port_t(MACH_PORT_NULL) else { throw LaunchdFailure(subject: subject, reason: .pipeUnavailable) }
        defer { _ = unsafe mach_port_deallocate(mach_task_self_, port) }
        guard let pipe = xpc_pipe_create_from_port(port, 0) else {
            throw LaunchdFailure(subject: subject, reason: .pipeUnavailable)
        }
        let message = makeRequest(port: port, label: label)
        configure(message)
        unsafe xpc_dictionary_set_uint64(message, "subsystem", subsystem)
        unsafe xpc_dictionary_set_uint64(message, "routine", routine)
        var reply: xpc_object_t?
        let status: Int32 = unsafe _xpc_pipe_interface_routine(pipe, routine, message, &reply, 0)
        guard status == 0 else { throw LaunchdFailure(subject: subject, xpcError: status) }
        guard let reply else { throw LaunchdFailure(subject: subject, reason: .pipeUnavailable) }
        let replyError = Int32(truncatingIfNeeded: unsafe xpc_dictionary_get_int64(reply, "error"))
        guard replyError == 0 else { throw LaunchdFailure(subject: subject, xpcError: replyError) }
        return reply
    }
}
