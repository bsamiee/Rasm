# [SYSTEM]

Operating system resources and long-running processes on macOS: confined and locked files, child and foreign processes, local sockets, and configured service groups with telemetry.

## [01]-[FILE_DESCRIPTORS]

`System.FileDescriptor` states each failure as an `Errno`. One `openat` takes an advisory lock (`O_EXLOCK`) and confines an untrusted name to a root directory (`O_RESOLVE_BENEATH`), and an inode comparison finds a file another writer replaced:

```swift
func openConfinedLocked(relativePath: FilePath, inside rootDirectory: FileDescriptor) throws(Errno) -> FileDescriptor {
    switch unsafe relativePath.withPlatformString({ cName in
        unsafe openat(rootDirectory.rawValue, cName, O_RDWR | O_CREAT | O_CLOEXEC | O_EXLOCK | O_NOFOLLOW | O_RESOLVE_BENEATH, 0o600)
    }) {
    case ..<0: throw Errno(rawValue: errno)
    case let raw: FileDescriptor(rawValue: raw)
    }
}

func isSameFile(_ descriptor: FileDescriptor, at path: FilePath) throws(Errno) -> Bool {
    let held = try Stat(descriptor), named = try Stat(path, followTargetSymlink: false)
    return (held.deviceID, held.inode) == (named.deviceID, named.inode)
}
```

- `O_RESOLVE_BENEATH` refuses a path leaving its root by `..`, symlink, or absolute name (`ENOTCAPABLE`), as `O_NOFOLLOW` reads the last part alone
- `*at` calls other than `openat` take `AT_RESOLVE_BENEATH`, and `System` `Stat` takes `Stat.Flags.resolveBeneath`
- `O_EXLOCK` locks inside `open`, with no window ahead of a separate `flock`, and blocks its thread until the holder closes unless `O_NONBLOCK` is set
- Paths from `proc_pidpath` resolve via `realpath` before comparing with `URL` paths because `resolvingSymlinksInPath()` strips `/private`

## [02]-[PROCESSES]

`Subprocess.run` starts a child with no shell and reads its output under a byte limit:

```swift
enum ToolFailure: Error { case unfinished(any Error), exited(TerminationStatus, diagnostics: String) }

func runTool(_ executable: FilePath, arguments: [String]) async throws(ToolFailure) -> String {
    let outcome = await Result {
        try await Subprocess.run(.path(executable), arguments: Arguments(arguments), output: .string(limit: 1_048_576), error: .string(limit: 65_536))
    }
    return switch outcome {
    case .success(let run) where run.terminationStatus.isSuccess: run.standardOutput
    case .success(let run): throw .exited(run.terminationStatus, diagnostics: run.standardError)
    case .failure(let error): throw .unfinished(error)
    }
}
```

Running processes are identified by PID and start time from `proc_pid_rusage`, as a PID alone is reused, and the call fails for another user's process:

```swift
struct ProcessIdentity: Hashable, Sendable {
    let pid: pid_t
    let startAbsoluteTime: UInt64

    static func of(_ pid: pid_t) -> Self? {
        withUnsafeTemporaryAllocation(of: rusage_info_v4.self, capacity: 1) { usage in
            switch unsafe usage.baseAddress!.withMemoryRebound(to: rusage_info_t?.self, capacity: 1, { unsafe proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }) {
            case 0: unsafe Self(pid: pid, startAbsoluteTime: usage[0].ri_proc_start_abstime)
            default: nil
            }
        }
    }
}
```

`kqueue` waits for the exit of a process that is no child, blocking its thread, so a custom executor or dedicated thread calls it. Failed registrations arrive as events too, flagged `EV_ERROR` with an errno in `data`:

```swift
func awaitExit(of pid: pid_t) throws(Errno) -> Int32 {
    switch kqueue() {
    case ..<0: throw Errno(rawValue: errno)
    case let queue: try exitStatus(of: pid, watchedBy: queue)
    }
}

private func exitStatus(of pid: pid_t, watchedBy queue: Int32) throws(Errno) -> Int32 {
    defer { _ = close(queue) }
    let change = unsafe kevent(
        ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
        fflags: UInt32(NOTE_EXIT) | UInt32(bitPattern: NOTE_EXITSTATUS), data: 0, udata: nil)
    return try withUnsafeTemporaryAllocation(of: kevent.self, capacity: 1) { event throws(Errno) in
        unsafe event.initialize(repeating: kevent())
        return switch (withUnsafePointer(to: change) { unsafe kevent(queue, $0, 1, event.baseAddress, 1, nil) }, unsafe event[0].flags & UInt16(EV_ERROR)) {
        case (..<1, _): throw Errno(rawValue: errno)
        case (_, 0): unsafe Int32(event[0].data)
        case _: throw unsafe Errno(rawValue: Int32(event[0].data))
        }
    }
}
```

- `Subprocess.run` throws on a failed launch or output past its `limit`, and a nonzero exit shows in `terminationStatus` alone
- Cancelling `Subprocess.run` kills its child and returns a `signaled` status with no `CancellationError`, which `Task.isCancelled` tells apart
- `standardOutput.strings()` also splits at U+2028, which JSON text can hold, so JSON lines take `separatedBy: .unicodeScalarSequence(["\n"])`
- Set `createSession` and `.gracefulShutDown(toProcessGroup: true, ...)` when child tools spawn grandchildren so cancellation cleans up the tree
- `toProcessGroup: true` without `createSession` or a `processGroupID` signals the inherited group, the calling process included
- `NOTE_EXITSTATUS` fails with `EACCES` unless its observer is a parent, a tracer, or allowed to signal the target, and with `ESRCH` once it ended
- `event.data` is a raw wait status, its exit code at `(status >> 8) & 0xff` and signal at `status & 0x7f`, which `makeProcessSource` never reports

## [03]-[LOCAL_SOCKETS]

`NetworkListener` serves framed `Codable` messages over a Unix socket, each connection in a child task, and its client is `NetworkConnection(to: .unix(path:))` over the same protocol stack:

```swift
func serve<Ask: Decodable & Sendable, Answer: Encodable & Sendable>(
    at path: FilePath, failed: @escaping @Sendable (any Error) -> Void, _ answer: @escaping @Sendable (Ask) async -> Answer
) async throws {
    let messages = NWParametersBuilder.parameters { Coder(receiving: Ask.self, sending: Answer.self, using: .json) { TCP() } }
    try await NetworkListener(using: messages.localEndpoint(.unix(path: path.string))).run { connection in
        do { try await connection.messages.reduce(into: ()) { _, message in try await connection.send(await answer(message.content)) } } catch { failed(error) }
    }
}
```

- Cancelling `run` returns without an error and leaves the socket file, which fails a later bind as `EADDRINUSE`, so unlink it after `run`
- Handlers that throw end their own connection and `run` never reports it, so `failed` takes each error
- `Coder` writes an 8-byte big-endian length ahead of each message, so a peer reading lines takes `TCP()` alone and `receive(atLeast:atMost:)`
- Paths past 104 bytes reach `ready` with no file created and no error, so refuse one by its `utf8.count`
- Default `umask` gives a socket file mode `0755`, which refuses other users and lets every program of its own user connect

## [04]-[SERVICES]

`ConfigReader` reads its providers in order, the first one holding a key answering, and one `ServiceGroup` runs every long-lived task of a process and turns signals into graceful shutdown, with `import UnixSignals` for signal names:

```swift
func runManagedService(config: ConfigReader, services: [any Service], logger: Logging.Logger) async throws {
    let signposter = OSSignposter(subsystem: "com.example.service", category: "Lifecycle")
    let interval = signposter.beginInterval("RunServiceGroup", id: signposter.makeSignpostID())
    defer { signposter.endInterval("RunServiceGroup", interval) }
    let logRetention = config.int(forKey: "telemetry.retentionDays", default: 7)
    logger.info("Starting service group", metadata: ["retentionDays": .stringConvertible(logRetention)])
    let group = ServiceGroup(services: services, gracefulShutdownSignals: [.sigint, .sigterm], cancellationSignals: [.sigquit], logger: logger)
    try await group.run()
}
```

- `int(forKey:default:)` also answers its default for a value failing conversion, no later provider asked, and `requiredInt(forKey:)` throws
- `AccessReporter` events show a failed conversion in `providerResults`, as `result` holds the default as a success
- `withLogger(_:_:)` binds `Logger.current` across child tasks in place of a logger parameter, and `Task.detached` drops the binding
- `SecretsSpecifier` names secret keys, and `AccessReporter` redacts their values in its log
- `ReloadingFileProvider` and OTel exporters are services, so the group runs them and `SIGTERM` flushes pending spans and metrics
- `cancelWhenGracefulShutdown` cancels work that never checks for shutdown, so a service ends on `SIGTERM`, while a blocking call still finishes
- `CancellationError` leaving a service's `run()` fails its whole group, so `run()` catches it around `cancelWhenGracefulShutdown`
- Child processes join a trace through `TRACEPARENT`, which an `Injector` over `[String: String]` writes to their environment and an `Extractor` reads
