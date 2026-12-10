# [THREADS]

Covers hangs, deadlocks, dispatch queues, and attaches of native programs on macOS. Use `tool:debugging` for `sample`, `spindump`, and pausing a hung session, and `references/sanitizers.md` for races.

## [01]-[DEADLOCKS]

Spindump reports of a blocked thread name its lock's owner for some primitives alone:

| [INDEX] | [PRIMITIVE]                                        | [OWNER]                               |
| :-----: | :------------------------------------------------- | :------------------------------------ |
|  [01]   | `std::mutex`, `pthread_mutex_t`                    | Named by spindump                     |
|  [02]   | `os_unfair_lock`                                   | Named by spindump                     |
|  [03]   | Serial dispatch queue waited on by `dispatch_sync` | Named by spindump                     |
|  [04]   | `std::shared_mutex`, `std::condition_variable`     | None, read the frames of every thread |
|  [05]   | `dispatch_semaphore_t`, `std::atomic::wait`        | None, read the frames of every thread |

- `Dispatch Thread Soft Limit Reached` in its output -> inspect blocked workers and work awaiting an available thread
- `dispatch_sync` onto the queue running its caller traps in `__DISPATCH_WAIT_FOR_QUEUE__` with a `BUG IN CLIENT OF LIBDISPATCH` message

At a stop, match owner thread IDs from spindump with `tid` in `thread list`. Use `thread select` and `bt` to follow wait dependencies until a cycle closes.

## [02]-[DISPATCH_QUEUES]

Blocks run from a queue show the worker that drains it, not the code that queued them. Queuing stacks need Xcode's recording library in the launch environment:

```json
{
    "env": {
        "DYLD_INSERT_LIBRARIES": "<developer>/usr/lib/libBacktraceRecording.dylib",
        "DYLD_LIBRARY_PATH": "/usr/lib/system/introspection"
    }
}
```

`<developer>` is the folder `xcode-select -p` prints. At a stop inside a block, repl `thread backtrace -e true` appends a thread numbered `4294967295` holding the `dispatch_async` or `dispatch_group_async` caller's stack, and prints none without the library.

## [03]-[ATTACHES]

Attaching can interrupt blocking system calls and change program behavior:
- Blocking `read`, `poll`, `kevent`, or `usleep` calls can return `-1` with `errno` equal to `EINTR`
- Formatted input can set a stream's error state when its underlying read fails
- If failure occurs at attach alone, launch under the debugger. Handle interruption at the system-call boundary according to each call's contract
