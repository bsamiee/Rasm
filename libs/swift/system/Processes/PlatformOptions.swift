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
        let flags = startSuspended ? Int16(POSIX_SPAWN_START_SUSPENDED) : 0
        switch (flags, descriptors.first) {
        case (0, nil): return self
        default:
            var options = self
            let configured = unsafe preSpawnProcessConfigurator
            unsafe options.preSpawnProcessConfigurator = { attributes, actions in
                try unsafe configured?(&attributes, &actions)
                switch flags {
                case 0: ()
                default:
                    var current: Int16 = 0
                    try checkPOSIX(unsafe posix_spawnattr_getflags(&attributes, &current))
                    try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, current | flags))
                }
                try descriptors.forEach { descriptor in try checkPOSIX(unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)) }
            }
            return options
        }
    }
}
