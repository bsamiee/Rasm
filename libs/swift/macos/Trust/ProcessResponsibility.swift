package import Darwin
internal import DarwinC.Quarantine
internal import Processes
package import System

// --- [OPERATIONS] ----------------------------------------------------------------------

package enum ProcessResponsibility {
    package static func responsible(for pid: pid_t) throws(Errno) -> pid_t {
        let responsible = responsiblePID(for: pid)
        return switch responsible {
        case 1...: responsible
        default: throw Errno(rawValue: errno)
        }
    }

    package static func disclaim() throws(Errno) {
        let process = getpid()
        let executable = try responsible(for: process) == process ? nil : ProcessInstance(of: process).executable()
        try executable.map { path throws(Errno) in
            var attributes: posix_spawnattr_t?
            defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
            let steps: [() -> Int32] = [
                { unsafe posix_spawnattr_init(&attributes) }, { unsafe setSpawnAttributesDisclaim(&attributes, disclaim: true) },
                { unsafe posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC)) },
                { unsafe path.withPlatformString { name in unsafe posix_spawn(nil, name, nil, &attributes, CommandLine.unsafeArgv, environ) } }
            ]
            throw Errno(rawValue: steps.lazy.map { step in step() }.first { code in code != 0 } ?? 0)
        }
    }
}
