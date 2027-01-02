---
name: tool-debugging
description: "Use when a program misbehaves at runtime and its cause is unproven (crash, hang, wrong value, breakpoint that never stops), covering the method from stop to report, debugger sessions, breakpoints, stops, hang and crash evidence, and cleanup"
---

# [TOOL_DEBUGGING]

Use the Tool plugin's `derang` MCP server to stop and inspect programs with runtime defects. Use macOS stack and crash reports when a program hangs or exits.

- Use the `debugging` skill of the program's language or host for its launch forms, attach routes, and runtime stack tools
- Use `code:test` for the test that keeps a fixed defect fixed

## [01]-[METHOD]

Every runtime defect runs these steps in order, each finished before the next:
1. Reproduce: smallest command failing the same way, run and quoted before any theory
2. Stop: one stop at the earliest line where state is in doubt, before any edit
3. Read: stop's answer first, then frames back from a wrong value to the frame that produced it
4. Cause: one sentence, `<X> causes it, as changing <Y> removes it`, weighed against one rival cause the same stop rules out
5. Prove: one change at the producing frame, and a stop at that line showing a correct value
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

| [INDEX] | [PROGRAM]                           | [ROUTE]                                                                |
| :-----: | :---------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | Fails from a command or test        | `session` `launch` with breakpoints                                    |
|  [02]   | Running with state worth keeping    | `session` `attach` by `pid`, `address` with `language`, or `websocket` |
|  [03]   | Running and hung                    | `sample`, then `attach` and `pause` to read the frames it names        |
|  [04]   | Ended in a crash it repeats         | Crash report, then `launch`, which stops at the fault                  |
|  [05]   | Ended in a crash it does not repeat | Crash report, or `attach` by `core` and `program`                      |

## [03]-[ANSWERS]

Answers lead with a session's stop, end, and output since its previous answer, then rows of the call:

| [INDEX] | [ROW]                                      | [MEANING]                                               |
| :-----: | :----------------------------------------- | :------------------------------------------------------ |
|  [01]   | `state: stopped, <reason>`                 | Stop on a breakpoint, step, exception, pause, or signal |
|  [02]   | `exception: <id>`, `trace: <line>`         | Exception of the stop with its message and stack text   |
|  [03]   | `frame <i>: <function>, <file>:<line>`     | Frame of the stopped thread, 0 the top                  |
|  [04]   | `frames <a>-<b>: <function> to <function>` | Run of frames outside program source, first and last    |
|  [05]   | `local <name>: <value>, type <T>, ref <n>` | Local of the selected frame, `ref` naming its children  |
|  [06]   | `changed <name>: <before> -> <after>`      | Changed value across stops in the same thread and stack |
|  [07]   | `state: exited, code <n>`                  | Program ended                                           |
|  [08]   | `unhit <file>:<line>`                      | Breakpoint bound and never stopped before the exit      |
|  [09]   | `unbound <file>:<line>`                    | Breakpoint never bound before the exit                  |
|  [10]   | `output: <line>`                           | Program or adapter line printed since the last answer   |
|  [11]   | `child <n>: <name>`                        | Child process the session follows                       |
|  [12]   | `session <id>: <state>`                    | Stop or end since the session's previous answer         |
|  [13]   | `state: running`                           | Program runs: run the code path, then `resume` `wait`   |

To read retained output, call `read` with `of: "output"` and `since: 0`. Each page gives the next `read` call before its lines. If the cursor does not advance, no newer lines are ready.

- Rows ending in `- <tool> {<arguments>}` name the call that reads more or waits again
- Errors name their reason and subject, quote the adapter's or tool's own text, and end in a `next:` row naming the call that recovers

## [04]-[BREAKPOINTS]

Call `breakpoints` with `session` alone to list states, stop counts, and declared exception filters. Give one form per breakpoint:
- `file` with `line` or `statement` -> source line, `column` picking a function on a line in JavaScript and C#, `near` resolving repeated statements
- `function` -> entry of a named function, where the adapter declares function breakpoints
- `watch` with `reference` of its containing scope or value -> native data breakpoint, added at a stop through `breakpoints` `add`

- Use `condition` to filter hits, `hit` for the adapter's hit-count syntax, and source `log` to print a message with `{expression}` interpolation
- Give `remove` the same target fields you gave `add`. Include the column for a specific location, or the reference and access mode for a data watch. Omit conditions and hit counts
- Set `exceptions` to the full list of filters to arm. A filter's `condition` takes an exception type in Python or an expression where supported

Breakpoint states and the next action:
- `bound` -> adapter accepted the line, no proof that a loaded copy of the code runs it
- `bound, moved to line <n>` -> adapter placed the breakpoint on line `<n>`
- `pending` -> adapter has yet to bind the breakpoint
- `failed` -> adapter refused the breakpoint

`session` `restart` matches statements against current source, keeps numeric line requests, and removes data breakpoints tied to the old process.

## [05]-[STOPS]

Calls on an existing session take its returned id as `session`. `read` `scopes` sets `of` to `scopes`, `resume` `wait` sets `action` to `wait`, and `repl` `<command>` is `evaluate` with `context` `repl` and `expression` set to the command.

Rules at a stop:
- Each stop is read before the next `resume`, as a step over an unread stop loses a value that moved
- Pass a `ref` from the current stop as `reference` for its program
- `read` `exception` gives stack text when the stop shows an exception summary
- `resume` `until` sets a temporary breakpoint at `file` and `line`. `goto` moves execution to that line when the adapter supports it
- Expressions that call functions run them at the stop, with their side effects
- Stopped programs serve nothing they host, so a client timing out during a stop is the stop's doing

## [06]-[FAILURES]

Readings and the next action:
- Native attach refused on macOS (`Not allowed to attach to process`, or no reason) -> hardened binary lacking `get-task-allow`: launch an own build
- `bound` and no stop where the code ran -> `read` `modules` for which copy loaded, then rebuild a binary that predates the edit
- `pending` after the module loaded -> `read` `modules` symbol status, then `dwarfdump --uuid` for native code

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
- `attach` by `core` and `program` reads one as a session stopped at its signal, which refuses `resume` and ends by `detach`

Symbols of native code:
- `dwarfdump --uuid <binary> <binary>.dSYM` prints both UUIDs, which match where file and line resolve
- Binaries with no dSYM keep debug information in object files: `nm -ap <binary> | rg ' OSO '` lists them, and LLDB refuses one changed since the link
- `dsymutil <binary>` writes the dSYM from those object files

## [08]-[CLEANUP]

Cleanup removes what the session added:
- Signals go to a pid the session started or attached to, by number, never a name or pattern
- Reports, cores, samples, and scratch files written leave with the session, and `/cores` takes back its mode
- Crash reports `~/Library/Logs/DiagnosticReports/<process>-*.ips`, one per abort or trap of a run, sanitizer and hardening aborts included
- `session` `list` shows each session's language, target, and phase. Check that the detached session id is absent

`detach` answer row `program:` and its next action:
- `ended`, `running` -> released
- `stopped` -> `ps -o stat= -p <pid>` starting `T` takes one `kill -CONT <pid>`
- `left running`, `left suspended ...`, `may be left suspended`, `unread ...` -> its answered request or new log line proves it runs, else end it

## [09]-[REPORT]

Report block, filled whole:

```text
Symptom:    <one sentence: error or value, process, build>
Reproduced: <command> -> <output> | no, because <difference>
Evidence:   <file:line, frame, value, artifact path>
Cause:      <one sentence> | unproven
Fix:        <file:line, change> | none
Left open:  <what was not verified, the probe that would settle it>
Removed:    <sessions, breakpoints, files, signals>
```
