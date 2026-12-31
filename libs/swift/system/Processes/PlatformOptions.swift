internal import Darwin
public import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension PlatformOptions {
    enum Group {
        case own
        case shared
    }

    var group: Group { (processGroupID.map { id in id == 0 } ?? createSession) ? .own : .shared }

    public static func session(shutDownWithin grace: Duration) -> Self {
        var options = Self()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: grace)]
        return options
    }

    public func spawning(startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = []) -> Self {
        let suspension = startSuspended ? Int16(POSIX_SPAWN_START_SUSPENDED) : nil
        var options = self
        let configured = unsafe preSpawnProcessConfigurator
        unsafe options.preSpawnProcessConfigurator = { attributes, actions in
            try unsafe configured?(&attributes, &actions)
            switch suspension {
            case let flag?:
                var flags: Int16 = 0
                try checkPOSIX(unsafe posix_spawnattr_getflags(&attributes, &flags))
                try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, flags | flag))
            case nil: break
            }
            try descriptors.forEach { descriptor in try checkPOSIX(unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)) }
        }
        return startSuspended || !descriptors.isEmpty ? options : self
    }
}
