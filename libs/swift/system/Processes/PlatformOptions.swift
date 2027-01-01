internal import Algorithms
internal import Darwin
internal import Encoding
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

    public func spawning(startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = [], disclaimResponsibility: Bool = false) -> Self {
        var options = self
        let configured = unsafe preSpawnProcessConfigurator
        unsafe options.preSpawnProcessConfigurator = { attributes, actions in
            try unsafe configured?(&attributes, &actions)
            try unsafe Self.configureSpawn(&attributes, &actions, startSuspended: startSuspended, inheriting: descriptors, disclaimResponsibility: disclaimResponsibility)
        }
        return startSuspended || !descriptors.isEmpty || disclaimResponsibility ? options : self
    }

    static func configureSpawn(
        _ attributes: inout posix_spawnattr_t?, _ actions: inout posix_spawn_file_actions_t?, startSuspended: Bool, inheriting descriptors: [FileDescriptor], disclaimResponsibility: Bool
    ) throws(Errno) {
        try unsafe (startSuspended ? suspend : nil)?(&attributes)
        try unsafe (disclaimResponsibility ? ProcessInstance.disclaimResponsibility(in:) : nil)?(&attributes)
        try descriptors.lazy.uniqued().forEach { descriptor throws(Errno) in try checkPOSIX(unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor.rawValue)) }
    }

    private static func suspend(_ attributes: inout posix_spawnattr_t?) throws(Errno) {
        var flags: Int16 = 0
        try checkPOSIX(unsafe posix_spawnattr_getflags(&attributes, &flags))
        try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, flags | Int16(POSIX_SPAWN_START_SUSPENDED)))
    }
}
