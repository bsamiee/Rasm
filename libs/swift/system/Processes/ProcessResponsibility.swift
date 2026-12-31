internal import CDarwin.Responsibility
public import Darwin
internal import Encoding
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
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
        switch try responsible(for: getpid()) {
        case getpid(): return
        default:
            let executable = try current().executable()
            var attributes: posix_spawnattr_t?
            try checkPOSIX(unsafe posix_spawnattr_init(&attributes))
            defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
            if #_hasSymbol(unsafe responsibility_spawnattrs_setdisclaim) {
                try checkPOSIX(unsafe responsibility_spawnattrs_setdisclaim(&attributes, 1))
            } else { throw .noFunction }
            try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)))
            try checkPOSIX(unsafe executable.withPlatformString { name in unsafe posix_spawn(nil, name, nil, &attributes, CommandLine.unsafeArgv, environ) })
        }
    }
}
