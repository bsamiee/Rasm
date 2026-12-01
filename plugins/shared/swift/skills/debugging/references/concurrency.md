# [CONCURRENCY]

Covers task trees, hung tasks, executor violations, and races. Commands run at a stop through `evaluate` with `context` `repl`, except those taking a pid.

## [01]-[TASKS]

Tasks read at a stop in this order:

| [INDEX] | [COMMAND]                                 | [PRINTS]                                                         |
| :-----: | :---------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `language swift task info`                | Current task: name, id, flags, priority, parent, children        |
|  [02]   | `language swift task tree -f <n>`         | Task tree with names, states, waits, and `<n>` async frames each |
|  [03]   | `language swift task list`                | Tasks the runtime holds                                          |
|  [04]   | `language swift task backtrace <address>` | Async frames of one task across its suspension points            |
|  [05]   | `language swift task select <address>`    | Task thread that later `repl` commands (`frame variable`) read   |

- `<address>` comes from `addr = <address>` of `tree`, as task numbers repeat
- States read `running`, `enqueued`, `suspended`, and `awaiting Task <n>`, with `<function> at <file>:<line>` per frame
- Names come from `Task(name:)` and `addTask(name:)`, and test runners name their own tasks (`[Swift Testing] test <test>()`)
- `task select` moves `repl` commands alone, and `read` and snapshots keep the stopped thread
- Tasks enqueued and never run answer `could not evaluate DW_OP_entry_value` for each local
- Tree and list print nothing for a task no thread runs and no task awaits (leaked continuation, unstructured task) -> `swift-inspect`

Snapshots without a session read a live process that holds `get-task-allow`:

```bash
xcrun swift-inspect dump-concurrency <pid>
```

- Output lists each task's flags, priority, async backtrace, and resume function, then actors and threads
- `unable to get task for pid <pid>: (os/kern) failure 0x5` -> no `get-task-allow` on the process, so debug a Debug build of it

## [02]-[HANGS]

Hung work separates by what its tasks wait on:
1. Output line `SWIFT TASK CONTINUATION MISUSE: <function> leaked its continuation without resuming it` -> that checked continuation never resumes
2. Attach, `resume` `{"action": "pause"}`, then `language swift task tree -f 8`: each waiting task names the task it awaits and its line
3. Awaited task `running` -> `language swift task select <address>`, then `frame variable`
4. Empty tree -> `swift-inspect dump-concurrency <pid>`, where an async backtrace names the suspended function
5. Main thread busy in program frames -> hang route of `tool:debugging`, or a Time Profiler trace of `references/instruments.md`

Actor reentrancy shows as state that differs between a stop before an `await` and one after it under the same task id.

## [03]-[EXECUTORS]

Executor violations trap with no breakpoint, state reading `exception, EXC_BREAKPOINT`:
- Runtime frames read `_dispatch_assert_queue_fail` for the main actor, then `_swift_task_checkIsolatedSwift` and `_checkExpectedExecutor`
- First program frame under them is isolated code that ran on another executor
- Calls reaching it through a `@preconcurrency` conformance or an Objective-C callback name the hop no compiler check covered

## [04]-[RACES]

Races go through these in order, each answering what the one before leaves open:
1. Compiler isolation errors of a Swift 6 language mode build
2. Thread sanitizer build, for races past `nonisolated(unsafe)`, locks, C, and Objective-C
3. Executor traps, for isolated code reached from another executor
4. Swift Concurrency trace of `references/instruments.md`, for actor hops and executor stalls
5. `swift-inspect dump-concurrency <pid>`, for a live process that must keep running

Thread sanitizer reports conflicting memory accesses and proves nothing about actor isolation or logical races.
