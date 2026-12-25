internal import CDarwin.Responsibility
package import Darwin
package import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    package static func responsible(for pid: pid_t) throws(Errno) -> pid_t {
        if #_hasSymbol(responsibility_get_pid_responsible_for_pid) {
            switch responsibility_get_pid_responsible_for_pid(pid) {
            case ...0: throw Errno(rawValue: errno)
            case let responsible: responsible
            }
        } else {
            throw .init(rawValue: ENOSYS)
        }
    }

    package static func disclaimResponsibility() throws(Errno) {
        switch try responsible(for: getpid()) {
        case getpid(): ()
        default:
            let executable = try current().executable()
            var attributes: posix_spawnattr_t?
            try checkPOSIX(unsafe posix_spawnattr_init(&attributes))
            defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
            let disclaimed = if #_hasSymbol(unsafe responsibility_spawnattrs_setdisclaim) { unsafe responsibility_spawnattrs_setdisclaim(&attributes, 1) } else { ENOSYS }
            try checkPOSIX(disclaimed)
            try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)))
            try checkPOSIX(unsafe executable.withPlatformString { name in unsafe posix_spawn(nil, name, nil, &attributes, CommandLine.unsafeArgv, environ) })
        }
    }
}
