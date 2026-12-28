# [SYSTEM]

Operating system resources and long-running processes on macOS: confined and locked files, child and foreign processes, local sockets, and configured service groups with telemetry.

## [01]-[FILE_DESCRIPTORS]

Take an advisory lock (`O_EXLOCK`) and confine path resolution (`O_RESOLVE_BENEATH`) in the same `openat` call. Compare file identities to detect replacement.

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
- Decide and change a shared file under one lock once `isSameFile` holds, as a lock follows its inode through a rename and guards nobody at the path
- Duplicated descriptors share one `flock`, so `LOCK_UN` goes ahead of `close` where a dispatch source holds another
- Numbered files shift from the oldest, removed first, as removing a path after its rename deletes what another process created there
- Replacing a file orders its bytes ahead of the rename with `F_BARRIERFSYNC`, as `F_FULLFSYNC` empties the whole drive's cache
- `FSEvents` holds the first event after a pause for its whole latency unless `kFSEventStreamCreateFlagNoDefer` is set
- Directories open through `O_EVTONLY` alone answer `fstat` with `ENOENT` once removed, so a watcher reading their state opens them `O_RDONLY`
- `URL.resourceValues(forKeys:)` repeats its first answer until the main run loop turns, and for good off the main thread, so dates come from `Stat`
- Paths from `proc_pidpath` resolve via `realpath` before comparing with `URL` paths because `resolvingSymlinksInPath()` strips `/private`

## [02]-[PROCESSES]

`Subprocess.run` starts a child with no shell and reads its output under a byte limit:

```swift
enum ToolFailure: Error { case unfinished(any Error), exited(TerminationStatus, diagnostics: String) }

func runTool(_ executable: FilePath, arguments: [String], outputLimit: Int, diagnosticsLimit: Int) async throws(ToolFailure) -> String {
    let outcome = await Result {
        try await Subprocess.run(.path(executable), arguments: Arguments(arguments), output: .string(limit: outputLimit), error: .string(limit: diagnosticsLimit))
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

- `Subprocess.run` throws on a failed launch or output past its `limit`, and a nonzero exit shows in `terminationStatus` alone
- Bodies read one `.sequence` output and collect the other under a limit, as a child blocks on a full pipe nobody reads
- `run` waits for its child after the body returns, so a body leaving early calls `execution.teardown(using:)`, as a silent child never ends
- Cancellation runs the configured teardown sequence. The child's exit status can still be returned, so read task cancellation separately
- Set `separatedBy: .unicodeScalarSequence(["\n"])` for LF-delimited text. Use byte framing for protocol-specific length and terminator rules
- Set `createSession` and `.gracefulShutDown(toProcessGroup: true, ...)` when child tools spawn grandchildren so cancellation cleans up the tree
- `toProcessGroup: true` without `createSession` or a `processGroupID` signals the inherited group, the calling process included
- Derive the child environment with `Environment.inherit.updating(_:)` over `Environment.Key`. Set an entry to `nil` to remove it
- Children `posix_spawn` starts from a Swift task inherit blocked SIGTERM, SIGINT, and SIGHUP, so `POSIX_SPAWN_SETSIGMASK` empties the mask
- Own reaping from the instant a child spawns, including when later setup fails. `Subprocess.run` owns its child through termination
- Use `DispatchSource.makeProcessSource` for exit notification. Read `EVFILT_PROC` from a watched `kqueue` when the caller also needs status
- `NOTE_EXITSTATUS` can fail with `EACCES`. Observe exit separately from status availability, and bind the observation to the process generation
- Read `event.data` as errno with `EV_ERROR`, or as a wait status with `NOTE_EXITSTATUS`. Close the queue in its dispatch cancel handler
- `ri_diskio_byteswritten` can fall between 2 reads, as the kernel subtracts totals it updates apart, so a change is `Int64(bitPattern: new &- old)`

## [03]-[LOCAL_SOCKETS]

`NetworkListener` serves framed `Codable` messages over a Unix socket, each connection in a child task, and its client is `NetworkConnection(to: .unix(path:))` over the same protocol stack:

```swift
func serve<Ask: Decodable & Sendable, Answer: Encodable & Sendable>(
    at path: FilePath, failed: @escaping @Sendable (any Error) -> Void, _ answer: @escaping @Sendable (Ask) async -> Answer
) async throws(any Error) {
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
func runManagedService(config: ConfigReader, services: [any Service], logger: Logging.Logger) async throws(any Error) {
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
- `makeMemoryPressureSource(eventMask: .all)` repeats `.warning` while pressure lasts, each a request of its own, and states no level at its start
- `ProcessInfo.hostName` resolves a name and can block on the network, where `sysctlbyname("kern.hostname", ...)` answers at once
- `OSLogStore` dates entries by a clock of its own that runs behind `Date.now`, so bounds on its entries come from the date of another entry
- `getEntries` over a whole log store can run for minutes, so read spans from `position(date:)` with `Task.checkCancellation()` between them
- Child processes join a trace through `TRACEPARENT`, which an `Injector` over `[String: String]` writes to their environment and an `Extractor` reads
