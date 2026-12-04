# [THREADS]

Covers hangs, deadlocks, dispatch queues, and attaches of native programs on macOS. Use `tool:debugging` for `sample`, `spindump`, and pausing a hung session, and `references/sanitizers.md` for races.

## [01]-[DEADLOCKS]

`sudo spindump <pid> 1 20 -onlyTarget -stdout` names the owner each blocked thread waits on, for some primitives alone:

| [INDEX] | [PRIMITIVE]                                        | [OWNER]                               |
| :-----: | :------------------------------------------------- | :------------------------------------ |
|  [01]   | `std::mutex`, `pthread_mutex_t`                    | Named by spindump                     |
|  [02]   | `os_unfair_lock`                                   | Named by spindump                     |
|  [03]   | Serial dispatch queue waited on by `dispatch_sync` | Named by spindump                     |
|  [04]   | `std::shared_mutex`, `std::condition_variable`     | None, read the frames of every thread |
|  [05]   | `dispatch_semaphore_t`, `std::atomic::wait`        | None, read the frames of every thread |

- `Dispatch Thread Soft Limit Reached` in its output -> every worker thread blocks, so work queued behind them never starts
- `dispatch_sync` onto the queue running the caller stops in `__DISPATCH_WAIT_FOR_QUEUE__`, and `process status -v` prints `BUG IN CLIENT OF LIBDISPATCH: dispatch_sync called on queue already owned by current thread`

Owner of a `std::mutex` at a stop, read from libc++'s `pthread_mutex_t` on macOS:
1. `p/x *(unsigned long(*)[8])&<mutex>` prints the mutex as eight words
2. Element `[3]` is the owner's thread ID, matched against `tid` in `thread list`
3. `thread select` of that thread and `bt` show the lock it waits on, which closes the cycle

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

Attaches interrupt the main thread's blocking system call:
- `read`, `poll`, `kevent`, and `usleep` on the main thread return `-1` with `errno` `EINTR`, and `sleep` returns early
- `std::cin >>` fails and sets `failbit`, so a program reading standard input ends at the attach
- Other threads' calls and `dispatch_semaphore_wait` continue
- Programs ending at an attach take a launch under the debugger, or retry their call on `EINTR`
