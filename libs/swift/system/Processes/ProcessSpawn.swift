public import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import Subprocess
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProcessInstance {
    @discardableResult public static func spawn(
        executable: FilePath, arguments: [String] = [], environment: [String: String]? = nil, workingDirectory: FilePath? = nil, createSession: Bool = false, discardStandardIO: Bool = true,
        input: FileDescriptor? = nil
    ) throws(Errno) -> (process: Self, exit: Deferred<ProcessExit, Never>) {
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
        func standard(_ descriptor: Int32, _ access: Int32) throws(Errno) {
            try checkPOSIX(
                discardStandardIO ? unsafe posix_spawn_file_actions_addopen(&actions, descriptor, _PATH_DEVNULL, access, 0) : unsafe posix_spawn_file_actions_addinherit_np(&actions, descriptor))
        }
        switch input {
        case .standardInput?: try checkPOSIX(unsafe posix_spawn_file_actions_addinherit_np(&actions, STDIN_FILENO))
        case let input?: try checkPOSIX(unsafe posix_spawn_file_actions_adddup2(&actions, input.rawValue, STDIN_FILENO))
        case nil: try standard(STDIN_FILENO, O_RDONLY)
        }
        try standard(STDOUT_FILENO, O_WRONLY)
        try standard(STDERR_FILENO, O_WRONLY)
        try checkPOSIX(unsafe workingDirectory?.withPlatformString { path in unsafe posix_spawn_file_actions_addchdir(&actions, path) } ?? 0)
        var pid: pid_t = 0
        try unsafe withCStringArray(arguments, executable: executable) { argv throws(Errno) in
            let path = try unsafe Errno.require(argv.pointee, or: .noMemory)
            let start = { (variables: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) in
                try checkPOSIX(unsafe posix_spawn(&pid, path, &actions, &attributes, argv, variables))
            }
            switch environment {
            case let custom?: try unsafe withCStringArray(custom.map { key, value in "\(key)=\(value)" }, start)
            case nil: try unsafe start(environ)
            }
        }
        try Errno.require(pid > 0, .noSuchProcess)
        let exit = Deferred<ProcessExit, Never>()
        let watch = try? ProcessExit.openWatch(of: pid).relinquish()
        let reaper = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        reaper.setEventHandler { [pid] in
            exit.resolve(ProcessExit(reaping: pid, seenBy: watch))
            reaper.cancel()
        }
        defer { reaper.activate() }
        do throws(Errno) { return (try record(of: pid, includingEnded: true).instance, exit) } catch {
            switch Result(catching: { () throws(Errno) in try TerminationStatus.unreaped(pid, options: WNOHANG) }) {
            case .success(.some), .failure(.noChildProcess): ()
            case .success(nil), .failure: kill(pid, SIGKILL)
            }
            throw error
        }
    }

    private static func withCStringArray<Value>(
        _ strings: [String], executable: FilePath? = nil, _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws(Errno) -> Value
    ) throws(Errno) -> Value {
        var pointers: [UnsafeMutablePointer<CChar>?] = unsafe [executable].compactMap(\.self).map { path in unsafe path.withPlatformString { name in unsafe strdup(name) } }
        unsafe pointers.append(contentsOf: strings.map { string in unsafe strdup(string) })
        defer { unsafe pointers.forEach { pointer in unsafe free(pointer) } }
        unsafe pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { buffer throws(Errno) in
            switch buffer.baseAddress {
            case let base? where unsafe !buffer.dropLast().contains(nil): try unsafe body(base)
            default: throw .noMemory
            }
        }
    }
}
