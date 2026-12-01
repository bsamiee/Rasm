# [INSTRUMENTS]

Covers `xcrun xctrace`, the command line of Instruments: recording, reading, and hang triage of a Swift process.

## [01]-[RECORD]

Recordings run headless and end at their time limit or the program's exit:

```bash
xcrun xctrace record --template 'Swift Concurrency' --no-prompt --time-limit 10s --output <dir>/<name>.trace --launch -- <bin>/<product> <args>
xcrun xctrace record --template 'Time Profiler' --no-prompt --time-limit 10s --output <dir>/<name>.trace --attach <pid>
```

| [INDEX] | [QUESTION]                               | [TEMPLATE]                     |
| :-----: | :--------------------------------------- | :----------------------------- |
|  [01]   | Task states, actors, executor queues     | `Swift Concurrency`            |
|  [02]   | Where time goes, busy hang               | `Time Profiler`                |
|  [03]   | Blocked thread, system calls, scheduling | `System Trace`                 |
|  [04]   | Who allocates                            | `Allocations`                  |
|  [05]   | Interface redraw cost                    | `SwiftUI`, `Animation Hitches` |

- `Swift Concurrency` records Swift Tasks, Swift Actors, Swift Executors, Time Profiler, Hangs, and Points of Interest tracks
- `xcrun xctrace list templates` and `list instruments` name what the installed Xcode holds, and `--instrument <name>` adds one
- `--env <VAR>=<value>` sets a variable of the launched process, and `--launch --` passes the program its arguments
- `OSSignposter` intervals of the program appear under Points of Interest

## [02]-[READ]

Reads go from the table of contents down:
1. `xcrun xctrace toc <trace> --format markdown` lists tracks with each summary, list, and call tree they hold
2. `xcrun xctrace show <trace> --track 'Swift Tasks' --summary 'Summary: Task States'` prints time per state and task name
3. `xcrun xctrace show <trace> --track 'Time Profiler' --calltree 'Profile' --include-source-info --format markdown` prints the call tree with lines
4. Same read with `--function invert-calltree` prints callees first

- Track and detail names come from `toc`, and `show` refuses a name the track lacks
- Summaries print as text alone, and call trees also as markdown
- `--time-start <time>` with `--duration <time>` restricts a read to one window
- Frames without names -> `xcrun xctrace symbolicate --input <trace> --dsym <dSYM> --output <trace>`, the dSYM matching the recorded binary's UUID
- Time Profiler samples, so its weights are time and never call counts

## [03]-[HANGS]

`xcrun xctrace triage <trace> --style hangs --format markdown` reports main-thread hangs of one process, longest first, each with its main thread's work:
- Traces need the Hangs and Time Profiler instruments, which `Swift Concurrency` records
- `--process <pid|name>` picks a process, and `--run <n>` a run, where the trace holds more than one
- High CPU during a hang -> busy, and the call tree names the work
- Low CPU -> blocked, and a `System Trace` recording names the wait
- Comparisons after a fix record the same input, template, and time window again
