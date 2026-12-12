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
        switch (startSuspended, descriptors.isEmpty) {
        case (false, true): return self
        default:
            var options = self
            let configured = unsafe preSpawnProcessConfigurator
            unsafe options.preSpawnProcessConfigurator = { attributes, actions in
                try unsafe configured?(&attributes, &actions)
                switch startSuspended {
                case true: try unsafe Self.suspendOnSpawn(&attributes)
                case false: break
                }
                try descriptors.forEach { descriptor in try Self.checkSpawn(unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)) }
            }
            return options
        }
    }

    private static func suspendOnSpawn(_ attributes: inout posix_spawnattr_t?) throws(Errno) {
        var flags: Int16 = 0
        try checkSpawn(unsafe posix_spawnattr_getflags(&attributes, &flags))
        try checkSpawn(unsafe posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_START_SUSPENDED)))
    }

    private static func checkSpawn(_ status: Int32) throws(Errno) {
        switch status {
        case 0: break
        default: throw Errno(rawValue: status)
        }
    }
}
