package import Darwin
import Processes
package import System
internal import SystemSPI.Quarantine

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ProcessResponsibility: Sendable {
    package static func responsible(for pid: pid_t) throws(Errno) -> pid_t {
        let responsible = rasm_responsibility_pid_get(pid)
        guard responsible > 0 else { throw Errno(rawValue: errno) }
        return responsible
    }

    package static func disclaim() throws(Errno) {
        let process: pid_t = getpid()
        guard try responsible(for: process) != process else { return }
        let executable = try ProcessInstance(of: process).executable()
        var attributes: posix_spawnattr_t?
        let initialized = unsafe posix_spawnattr_init(&attributes)
        guard initialized == 0 else { throw Errno(rawValue: initialized) }
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
        let disclaimed = unsafe rasm_responsibility_spawnattrs_disclaim_set(&attributes, true)
        guard disclaimed == 0 else { throw Errno(rawValue: disclaimed) }
        let flagged = unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC))
        guard flagged == 0 else { throw Errno(rawValue: flagged) }
        let spawned = unsafe executable.withPlatformString { path in unsafe posix_spawn(nil, path, nil, &attributes, CommandLine.unsafeArgv, environ) }
        throw Errno(rawValue: spawned)
    }
}
