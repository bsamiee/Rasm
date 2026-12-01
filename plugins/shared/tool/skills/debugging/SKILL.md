---
name: debugging
description: "Use when a program misbehaves at runtime and its cause is unproven (crash, hang, wrong value, breakpoint that never stops), covering the method from stop to report, debugger sessions, breakpoints, stops, hang and crash evidence, and cleanup"
---

# [TOOL_DEBUGGING]

Covers runtime defects of programs the `debugger` MCP server drives, and the evidence a hang or crash leaves on macOS.

- Use the `debugging` skill of the program's language or host for its launch forms, attach routes, and runtime stack tools
- Use `code:test` for the test that keeps a fixed defect fixed

## [01]-[METHOD]

Every runtime defect runs these steps in order, each finished before the next:
1. Reproduce: smallest command failing the same way, run and quoted before any theory
2. Stop: one stop at the earliest line where state is in doubt, before any edit
3. Read: stop's answer first, then frames back from a wrong value to the frame that produced it
4. Cause: one sentence, `<X> causes it, as changing <Y> removes it`, weighed against one rival cause the same stop rules out
5. Prove: one change at the producing frame, a stop at that line showing a correct value, then reproduction and covering tests passing
6. Report: every session detached and every artifact removed, then the report block filled

Evidence rules:
- Conclusions cite a stop (file and line, frame, value) or an artifact by path (report, core, sample)
- Answers and outputs are quoted as printed, with the call or command that printed them
- Green reruns, smaller counts, and passing retries prove no fix, as a fix changes the value or path at the stop
- `unhit` breakpoints prove unreached code only after a breakpoint near them stopped in the same run, as adapters bind lines of code never loaded
- Prints take `log` breakpoints before any edit to the source

Attempts stop at these limits, then report what each tried:

| [INDEX] | [LOOP]                            | [LIMIT]         | [THEN]                                           |
| :-----: | :-------------------------------- | :-------------- | :----------------------------------------------- |
|  [01]   | Waits answering `state: running`  | 4               | `pause`, read every thread, move the breakpoints |
|  [02]   | Attach by one route               | 1               | Next route, refusal quoted                       |
|  [03]   | Fixes with no proof               | 3               | Stop, name what each fix changed                 |
|  [04]   | Attempts at a tool or host defect | 2               | Stop, hand over the evidence                     |
|  [05]   | Searches for a reproduction       | Each route once | Stop, name the artifact that would decide it     |

## [02]-[ROUTES]

Program state decides the first call:

| [INDEX] | [PROGRAM]                           | [ROUTE]                                                         |
| :-----: | :---------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Fails from a command or test        | `session` `launch` with breakpoints                             |
|  [02]   | Running with state worth keeping    | `session` `attach` by pid, address, or websocket                |
|  [03]   | Running and hung                    | `sample`, then `attach` and `pause` to read the frames it names |
|  [04]   | Ended in a crash it repeats         | Crash report, then `launch`, which stops at the fault           |
|  [05]   | Ended in a crash it does not repeat | Crash report or core alone                                      |

## [03]-[ANSWERS]

Answers lead with rows of what any session did since the previous call, then rows of the session called:

| [INDEX] | [ROW]                                      | [MEANING]                                                         |
| :-----: | :----------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | `state: stopped, <reason>`                 | Stop on a breakpoint, step, exception, pause, or signal           |
|  [02]   | `exception: <id>`, `trace: <line>`         | Exception of the stop with its message and stack text             |
|  [03]   | `frame <i>: <function>, <file>:<line>`     | Frame of the stopped thread, 0 the top                            |
|  [04]   | `frames <a>-<b>: external, no source`      | Run of frames with no source on disk                              |
|  [05]   | `local <name>: <value>, type <T>, ref <n>` | Local of the first frame with source, `ref` naming its children   |
|  [06]   | `changed <name>: <before> -> <after>`      | Local a repeated stop in one frame changed, `changed: none` alone |
|  [07]   | `state: exited, code <n>`                  | Program ended                                                     |
|  [08]   | `unhit <file>:<line>`                      | Breakpoint bound and never stopped before the exit                |
|  [09]   | `unbound <file>:<line>`                    | Breakpoint never bound before the exit                            |
|  [10]   | `output: <line>`                           | Program or adapter line printed since the last answer             |
|  [11]   | `child <n>: <name>`                        | Child process the session follows                                 |
|  [12]   | `session <m> state: <state>`               | Another session stopped or ended                                  |
|  [13]   | `state: running`                           | Program runs: run the code path, then `resume` `wait`             |

- Rows ending in `- <tool> {<arguments>}` name the call that reads more or waits again
- Refused calls answer their reason and a `next:` row naming the call that recovers
- Calls name `session` wherever another agent starts sessions on one connection, as each start moves the target

## [04]-[BREAKPOINTS]

Breakpoint states and the next action:
- `statement: <text> in <file>, lines <list>` -> text matched no line or more than one, and `near: <line>` picks the nearest
- `refused: <capability> undeclared` -> adapter lacks conditions, hit counts, logpoints, or function breakpoints: stop plain, read with `evaluate`
- `bound` -> adapter accepted the line, no proof that a loaded copy of the code runs it
- `bound, moved to line <n>` -> asked line holds no code, and the stop comes at line `<n>`
- `pending` -> module not loaded yet, reading `bound` once it loads
- `failed` -> adapter refused the line, its message following
- `program exited` or `session failed` -> `session` `restart`, or a new `launch` carrying the breakpoints

`restart` keeps each breakpoint at its resolved line, so an edit that moves lines takes `detach` and a new `launch` by statement.

## [05]-[STOPS]

Calls written `<tool>` `<value>` name a tool and its main argument: `read` `scopes` reads `of` `scopes`, `resume` `wait` takes `action` `wait`, and `repl` `<command>` is `evaluate` with `context` `repl`.

Rules at a stop:
- Each stop is read before the next `resume`, as a step over an unread stop loses a value that moved
- Refs expire at the next stop, and `ref: <n> unread at this stop` takes `read` `scopes` again
- Expressions that call functions run them at the stop, with their side effects
- Stopped programs serve nothing they host, so a client timing out during a stop is the stop's doing

## [06]-[FAILURES]

Readings and the next action:
- `missing: <adapter> on the PATH` -> `cwd` inside a project that installs the adapter, or install it in the program's project
- `stale build: <source>` -> build again, then `launch`
- `not an object file`, `is a source` -> `launch` the program its build wrote
- `no process: <pid>` -> process ended, `pgrep -lf <name>` finds the pid of its successor
- `session not started` with `output:` lines -> act on the adapter's printed lines, never repeating the call
- `adapter died` -> `read` `output` tail, then the next route
- Native attach refused on macOS (`Not allowed to attach to process`, or no reason) -> hardened binary lacking `get-task-allow`: launch an own build
- `bound` and no stop where the code ran -> `read` `modules` for which copy loaded, then rebuild a binary that predates the edit
- `pending` after the module loaded -> `read` `modules` symbol status, then `dwarfdump --uuid` for native code
- `pause: no stop in <n> s` -> `resume` `wait`
- `pause: adapter repl frame` -> breakpoint on a line that runs, as the pause landed in the adapter's own frame

Flags of `codesign -dv <binary>` holding `runtime` mark a hardened binary, which attaches only with `com.apple.security.get-task-allow` in `codesign -d --entitlements - <binary>`. Copies re-signed with it attach and lose grants keyed to the original signature.

## [07]-[EVIDENCE]

Hang of a live process, read with no session:
1. `sample <pid> 2 1 -file <report>`: every thread's stack over 2 seconds at 1 ms, of a hardened process refusing attach too
2. `sudo spindump <pid> 2 10 -onlyTarget -o <report>`: wait reasons and kernel frames, `Deadlocked:` naming threads waiting on each other
3. Frames of own code -> `attach`, then `pause` or a breakpoint at that frame
4. Frames of an interpreter or runtime loop alone -> stack tool of the language's `debugging` skill

Crash with no live process:
1. `ls -t ~/Library/Logs/DiagnosticReports/<process>-*.ips` lists reports newest first, system daemons' under `/Library/Logs/DiagnosticReports`
2. `xcrun crashlog -t <binary> <report>.ips </dev/null` prints the crashed thread with file, line, and source
3. `-t` names a build whose UUID the report holds, as reports can redact its path (`/private/tmp/*/<binary>`) and lose file and line
4. Crash it repeats -> `launch` stops at the faulting instruction with frames and locals, no breakpoint needed

Cores:
- `evaluate` `repl` `process save-core --style modified-memory <path>` writes a core of a stopped native session
- Kernel cores of a crash need `get-task-allow` on their binary, `ulimit -c unlimited` in its launching shell, and `/cores` writable by its user
- Kernel cores hold the whole address space, gigabytes for a small program
- `xcrun lldb --batch -c <core> -o 'thread backtrace all' -- <binary>` reads every thread of one

Symbols of native code:
- `dwarfdump --uuid <binary> <binary>.dSYM` prints both UUIDs, which match where file and line resolve
- Binaries with no dSYM keep debug information in object files: `nm -ap <binary> | rg ' OSO '` lists them, and LLDB refuses one changed since the link
- `dsymutil <binary>` writes the dSYM from those object files

## [08]-[CLEANUP]

Cleanup removes what the session added:
- Signals go to a pid the session started or attached to, by number, never a name or pattern
- Reports, cores, samples, and scratch files written leave with the session, and `/cores` takes back its mode
- `session` `list` answers `sessions: none` at the end

`detach` answer row `program:` and its next action:
- `ended`, `running` -> released
- `stopped` -> `ps -o stat= -p <pid>` starting `T` takes one `kill -CONT <pid>`
- `left running`, `left suspended ...`, `may be left suspended ...`, `unread ...` -> its answered request or new log line proves it runs, else end it

## [09]-[REPORT]

Report block, filled whole:

```text
Symptom:    <one sentence: error or value, process, build>
Reproduced: <command> -> <output> | no, because <difference>
Evidence:   <file:line, frame, value, artifact path>
Cause:      <one sentence> | unproven
Fix:        <file:line, change> | none
Proof:      <command> -> <output>
Left open:  <what was not verified, the probe that would settle it>
Removed:    <sessions, breakpoints, files, signals>
```
