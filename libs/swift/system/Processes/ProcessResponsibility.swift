internal import CDarwin.Responsibility
public import Darwin
internal import Encoding
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    public func responsible() throws(Errno) -> Self {
        try read { () throws(Errno) in
            let owner = try Self.responsible(for: pid)
            return try owner == pid ? self : Self(of: owner)
        }
    }

    public static func responsible(for pid: pid_t) throws(Errno) -> pid_t {
        try Errno.require(pid > 0, .noSuchProcess)
        if #_hasSymbol(responsibility_get_pid_responsible_for_pid) {
            errno = 0
            let responsible = responsibility_get_pid_responsible_for_pid(pid)
            let failure = errno
            try Errno.require(responsible > 0, failure == 0 ? .noSuchProcess : Errno(rawValue: failure))
            return responsible
        }
        throw .noFunction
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

    static func disclaimResponsibility(in attributes: inout posix_spawnattr_t?) throws(Errno) {
        if #_hasSymbol(unsafe responsibility_spawnattrs_setdisclaim) { try checkPOSIX(unsafe responsibility_spawnattrs_setdisclaim(&attributes, 1)) } else { throw .noFunction }
    }
}
