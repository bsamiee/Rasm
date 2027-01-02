# [THREADS]

Use `tool:tool-debugging` to collect hang traces.

## [01]-[DEADLOCKS]

On macOS, spindump can report wait targets for mutexes, unfair locks, and synchronous waits on serial dispatch queues.

- Match reported IDs to `tid` in `thread list`. Follow each owner with `thread select -t <tid>` and `bt` to test for a cycle
- For ownerless waits, use `thread backtrace all` to find who can satisfy the condition, release the semaphore, or notify the atomic
- At `Dispatch Thread Soft Limit Reached`, inspect blocked workers and work awaiting an available worker
- At `__DISPATCH_WAIT_FOR_QUEUE__`, inspect synchronous dispatch to the caller's own serial queue or a shared serial target queue

## [02]-[DISPATCH_QUEUES]

To recover the enqueue stack of a dispatch block, launch with Xcode's recording library:

```json
{
    "env": {
        "DYLD_INSERT_LIBRARIES": "<developer>/usr/lib/libBacktraceRecording.dylib",
        "DYLD_LIBRARY_PATH": "/usr/lib/system/introspection"
    }
}
```

`<developer>` is the full Xcode developer directory. At a stop inside the block, `thread backtrace -e true` prints the extended enqueue stack when recorded.

## [03]-[ATTACHES]

Attaching can interrupt blocking calls with `EINTR`, and an interrupted read can set a stream's error state. If the failure occurs only on attach, launch under the debugger and inspect interruption at the system-call boundary.
