internal import Darwin
public import Subprocess
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PlatformOptions {
    public static func session(shutDownWithin grace: Duration) -> Self {
        var options = Self()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: max(.zero, grace))]
        return options
    }

    public func spawning(startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = []) -> Self {
        var options = self
        let configured = unsafe preSpawnProcessConfigurator
        unsafe options.preSpawnProcessConfigurator = { attributes, actions in
            try unsafe configured?(&attributes, &actions)
            var flags: Int16 = 0
            try checkPOSIX(unsafe posix_spawnattr_getflags(&attributes, &flags))
            try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, startSuspended ? flags | Int16(POSIX_SPAWN_START_SUSPENDED) : flags))
            try descriptors.forEach { descriptor in try checkPOSIX(unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)) }
        }
        return options
    }
}
