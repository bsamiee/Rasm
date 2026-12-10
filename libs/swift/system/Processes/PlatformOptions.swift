internal import Darwin
package import Subprocess
package import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlatformOptions {
    package static func session(shutDownWithin grace: Duration) -> Self {
        var options = Self()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: grace)]
        return options
    }

    package func spawning(startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = []) -> Self {
        var options = self
        let configured = unsafe preSpawnProcessConfigurator
        unsafe options.preSpawnProcessConfigurator = { attributes, actions in
            try unsafe configured?(&attributes, &actions)
            if startSuspended {
                var flags: Int16 = 0
                let read = unsafe posix_spawnattr_getflags(&attributes, &flags)
                guard read == 0 else { throw Errno(rawValue: read) }
                let suspended = unsafe posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_START_SUSPENDED))
                guard suspended == 0 else { throw Errno(rawValue: suspended) }
            }
            for descriptor in descriptors {
                let inherited = unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)
                guard inherited == 0 else { throw Errno(rawValue: inherited) }
            }
        }
        return options
    }
}
