internal import Algorithms
public import Concurrency
internal import Darwin
internal import Encoding
internal import Files
internal import Subprocess
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    @discardableResult public static func spawn(
        executable: FilePath, arguments: [String] = [], environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false, discardStandardIO: Bool = true,
        input: FileDescriptor? = nil, output: FileDescriptor? = nil, error: FileDescriptor? = nil, startSuspended: Bool = false, inheriting descriptors: [FileDescriptor] = [],
        disclaimResponsibility: Bool = false
    ) throws(Errno) -> (process: Self, exit: Deferred<ProcessExit, Never>) {
        let variables = try environment.map { entries throws(Errno) in
            try entries.map { key, value throws(Errno) in
                try Errno.require(!key.isEmpty && !key.utf8.contains(UInt8(ascii: "=")), .invalidArgument)
                return "\(key)=\(value)"
            }
        }
        var attributes: posix_spawnattr_t?
        try checkPOSIX(unsafe posix_spawnattr_init(&attributes))
        defer { _ = unsafe posix_spawnattr_destroy(&attributes) }
        var (blocked, reset) = (sigset_t(), sigset_t())
        _ = unsafe (sigemptyset(&blocked), sigfillset(&reset), sigdelset(&reset, SIGKILL), sigdelset(&reset, SIGSTOP))
        try checkPOSIX(unsafe posix_spawnattr_setsigmask(&attributes, &blocked))
        try checkPOSIX(unsafe posix_spawnattr_setsigdefault(&attributes, &reset))
        let flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | (createSession ? POSIX_SPAWN_SETSID : 0)
        try checkPOSIX(unsafe posix_spawnattr_setflags(&attributes, Int16(flags)))
        var actions: posix_spawn_file_actions_t?
        try checkPOSIX(unsafe posix_spawn_file_actions_init(&actions))
        defer { _ = unsafe posix_spawn_file_actions_destroy(&actions) }
        let streams: [(target: FileDescriptor, source: FileDescriptor?)] = [(.standardInput, input), (.standardOutput, output), (.standardError, error)]
        let redirects = streams.filter { target, source in source.map { $0 != target } ?? (discardStandardIO && !descriptors.contains(target)) }
        let inherited = (descriptors + streams.map(\.target)).filter { descriptor in !redirects.contains { $0.target == descriptor } }
        try unsafe PlatformOptions.configureSpawn(&attributes, &actions, startSuspended: startSuspended, inheriting: inherited, disclaimResponsibility: disclaimResponsibility)
        try checkPOSIX(unsafe workingDirectory?.withPlatformString { path in unsafe posix_spawn_file_actions_addchdir(&actions, path) } ?? 0)
        let overwritten = redirects.map(\.target).filter { source in redirects.contains { $0.source == source && $0.target.rawValue > source.rawValue } }
        var saved = UniqueArray<OwnedFileDescriptor>(capacity: overwritten.count)
        defer { extendLifetime(saved) }
        let originals = try overwritten.map { source throws(Errno) in
            let copy = try source.duplicate(minimum: STDERR_FILENO + 1)
            let descriptor = copy.descriptor
            try Errno.require(!inherited.contains(descriptor) && !redirects.contains { $0.source == descriptor }, .badFileDescriptor)
            saved.append(copy)
            return (source: source, descriptor: descriptor)
        }
        try redirects.forEach { target, source throws(Errno) in
            switch source {
            case let source?:
                let file = originals.first { $0.source == source }?.descriptor ?? source
                try checkPOSIX(unsafe posix_spawn_file_actions_adddup2(&actions, file.rawValue, target.rawValue))
            case nil: try checkPOSIX(unsafe posix_spawn_file_actions_addopen(&actions, target.rawValue, _PATH_DEVNULL, target == .standardInput ? O_RDONLY : O_WRONLY, 0))
            }
        }
        var pid: pid_t = 0
        try unsafe withCStringArray(arguments, executable: executable) { argv throws(Errno) in
            let path = try unsafe Errno.require(argv.pointee, or: .invalidArgument)
            let start = { (variables: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) in try checkPOSIX(unsafe posix_spawn(&pid, path, &actions, &attributes, argv, variables)) }
            switch variables {
            case let custom?: try unsafe withCStringArray(custom, start)
            case nil: try unsafe start(environ)
            }
        }
        try Errno.require(pid > 0, .noSuchProcess)
        return try ownChild(pid)
    }

    private static func withCStringArray(_ strings: [String], executable: FilePath? = nil, _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) -> Void) throws(Errno) {
        var bytes = executable.map { path in unsafe path.withPlatformString { name in unsafe Array(UnsafeBufferPointer(start: name, count: path.length + 1)) } } ?? []
        bytes.append(contentsOf: strings.lazy.flatMap(\.utf8CString))
        let count = strings.count + (executable == nil ? 0 : 1)
        let offsets: [Int] = bytes.lazy.split(separator: 0, maxSplits: count + 1, omittingEmptySubsequences: false).map(\.startIndex)
        try Errno.require(offsets.count == count + 1, .invalidArgument)
        try bytes.withUnsafeMutableBufferPointer { buffer throws(Errno) in
            var pointers = unsafe offsets.dropLast().map { offset in unsafe buffer.baseAddress?.advanced(by: offset) }
            unsafe pointers.append(nil)
            try unsafe body(&pointers)
        }
    }
}
