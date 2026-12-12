package import Darwin
internal import DarwinC.Quarantine
package import System

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ProcessResponsibility {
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

    package static func disclaim() throws(Errno) {
        let process = getpid()
        let executable = try responsible(for: process) == process ? nil : ProcessInstance(of: process).executable()
        try executable.map { path throws(Errno) in
            var attributes: posix_spawnattr_t?
            let initialized = unsafe posix_spawnattr_init(&attributes)
            try requireSuccess(initialized)
            defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
            let disclaimed = if #_hasSymbol(unsafe responsibility_spawnattrs_setdisclaim) { unsafe responsibility_spawnattrs_setdisclaim(&attributes, 1) } else { ENOSYS }
            try requireSuccess(disclaimed)
            try requireSuccess(unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)))
            try requireSuccess(unsafe path.withPlatformString { name in unsafe posix_spawn(nil, name, nil, &attributes, CommandLine.unsafeArgv, environ) })
        }
    }

    private static func requireSuccess(_ status: Int32) throws(Errno) {
        switch status {
        case 0: ()
        case let failure: throw .init(rawValue: failure)
        }
    }
}
