---
name: debugging
description: "Use when C# or another CoreCLR program misbehaves at runtime and its cause is unproven (wrong value, failing test, exception, hang, crash, breakpoint that never stops), covering DNCDbg launches and attaches, held starts, test runners, PDB documents, exception stops, expressions, live process reads, and dumps"
---

# [DOTNET_DEBUGGING]

Covers C# and every CoreCLR program, test assembly, and component a test loads, which server `debugger` drives for `language` `dotnet` through DNCDbg. Use `tool:debugging` for the method, session lifecycle, breakpoint states, stops, detach, and macOS crash reports. Use `dotnet:codelens` for static reads of a stack trace, a throw site, generated source, or IL, and `msbuild:diagnostics` for a failing build.

[REFERENCES]:
- [01]-[DUMPS](references/dumps.md): Crash and hang dumps, test runner dumps, crash reports, SOS commands, and native frames

## [01]-[GATE]

Facts read before a session, in order:
1. `dncdbg --version` answers on the program folder's PATH, else a `viewizard/dncdbg` release archive installs it beside `libdbgshim`
2. `dotnet build <project> -c Debug -p:ContinuousIntegrationBuild=true` writes `<dll>`, the program or test assembly that runs the code
3. `<dll>` or the apphost beside it is `program`, never a project or source file

Build facts:
- Debug keeps the locals and sequence points C# optimization removes
- Server sends a breakpoint file inside the client's repository as `/_/<path from the repository root>`
- `ContinuousIntegrationBuild` writes PDB documents in that `/_/` form, so breakpoints bind exactly, given a repository with a commit
- Documents holding absolute paths bind by file name alone in DNCDbg 1.3.0, to any assembly holding a file of that name
- Releases after DNCDbg 1.3.0 match path suffixes, so absolute-path documents bind none of the server's `/_/` paths

## [02]-[ROUTES]

Question to route:

| [INDEX] | [QUESTION]                                   | [ROUTE]                                                        |
| :-----: | :------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Value or path at a line of a program         | `launch` with line breakpoints (`[03]`)                        |
|  [02]   | Failing test                                 | Test assembly launched with its one-test filter (`[05]`)       |
|  [03]   | Startup of a program another tool starts     | Held start, then `attach` (`[04]`)                             |
|  [04]   | Running process with state worth keeping     | `attach` by pid (`[04]`)                                       |
|  [05]   | Hang or high CPU of a live process           | `dotnet-stack report` (`[07]`), then `attach` and `pause`      |
|  [06]   | Allocation, GC, contention, thread pool rate | `dotnet-counters`, then `dotnet-trace` (`[07]`)                |
|  [07]   | Process died, or a hang to keep              | [references/dumps.md](references/dumps.md)                     |
|  [08]   | Analyzer, code fix, generator                | Its verifier test (`[05]`), breakpoint in the component source |
|  [09]   | Exception text with a stack trace alone      | `resolve_stack_trace` of `dotnet:codelens`, then row `[01]`    |

## [03]-[LAUNCH]

Launch call, its breakpoints bound before `Main` runs:

```json
{
    "action": "launch",
    "language": "dotnet",
    "program": "<dll>",
    "args": ["<argument>"],
    "breakpoints": [{ "file": "<absolute source path>", "statement": "<line text>" }]
}
```

Launch facts:
- `stop_on_entry: true` stops at the first line of `Main` with its arguments readable
- `functions: [{name}]` binds `Namespace.Type.Method`, `Type.Method`, or `Method` of a synchronous method
- Function breakpoints on an `async` method or iterator bind nothing, so the program runs past them: line breakpoint inside it
- Release builds launched read locals, as DNCDbg turns JIT optimization off for an assembly with symbols

`settings` lays DNCDbg keys over the launch or attach configuration:

| [INDEX] | [KEY]                                               | [EFFECT]                                                        |
| :-----: | :-------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `justMyCode: false`                                 | Frames and steps inside assemblies without symbols              |
|  [02]   | `enableStepFiltering: false`                        | `step_in` enters property accessors and operators               |
|  [03]   | `expressionEvaluationOptions.allowImplicitFuncEval` | `false` shows values without running getters                    |
|  [04]   | `expressionEvaluationOptions.allowToString`         | `false` shows values without `ToString()` or display attributes |
|  [05]   | `stopAtEntry: true`                                 | Attach to a held start stops at `Main`                          |

Values display through `ToString()`, `[DebuggerDisplay]`, and getters, each run at the stop. With implicit evaluation off, `<expression>,ac` runs one.

## [04]-[ATTACH]

Held start, for code that runs before an attach could reach it:

```bash
DOTNET_DefaultDiagnosticPortSuspend=1 <command> &
```

- Runtime pauses before `Main`, prints `The runtime has been configured to pause during startup`, and `$!` is `<pid>`
- Variable holds every .NET process it reaches, so it stands on the program's own command, as `dotnet run` and `dotnet test` hold the CLI itself
- Attach resumes the runtime once its breakpoints bind
- `Debugger.Launch()` starts no debugger on macOS: it returns `true` and `Debugger.IsAttached` stays `false`

`session` `{action: "attach", language: "dotnet", pid: <pid>, breakpoints}` attaches:
- Server runs DNCDbg with the target's `TMPDIR`, the folder of its `clr-debug-pipe-<pid>-*` pipes
- `no CoreCLR debugger pipe: pid <pid>, TMPDIR <folder>` -> process runs no CoreCLR, or started with `DOTNET_EnableDiagnostics=0`
- Hardened processes attach with no `get-task-allow`, as DNCDbg reads the runtime over its pipes

## [05]-[TESTS]

Test assemblies run one test under `launch` of `<tests.dll>` with `exceptions: ["user-unhandled"]`, which stops at the failing assertion:

| [INDEX] | [RUNNER]                   | [SIGN]                               | [ARGS]                                    |
| :-----: | :------------------------- | :----------------------------------- | :---------------------------------------- |
|  [01]   | `xunit.v3`                 | `<tests> --help` lists `-method`     | `["-method", "<Namespace.Class.Method>"]` |
|  [02]   | Microsoft.Testing.Platform | `<tests> --help` lists `--filter`    | `["--filter", "<expression>"]`            |
|  [03]   | VSTest                     | `testhost.dll` beside it, no apphost | None, held host and `attach` in place     |

- `<tests> -list methods` (`xunit.v3`) and `<tests> --list-tests` (platform) print the names a filter takes
- `--filter` takes `FullyQualifiedName~<name>` where the framework reads VSTest filters, other frameworks name their option in `--help`
- Assertion stops list the assertion library's frames above the test frame, which `read` `{of: "scopes", frame: <i>}` reads
- Test timeouts and long-running detection of `xunit.v3` turn off under a debugger

VSTest holds its host on `VSTEST_HOST_DEBUG=1 dotnet test <project> --filter "FullyQualifiedName~<name>"`, which prints `Process Id: <pid>, Name: dotnet` and waits for the attach. A platform test started by another tool takes `--debug` or `TESTINGPLATFORM_WAIT_ATTACH_DEBUGGER=1` and prints `Waiting for debugger to attach... Process Id: <pid>`.

## [06]-[STOPS]

`exceptions` takes the filters DNCDbg declares, each stopping at:

| [INDEX] | [FILTERS]            | [STOPS]                                                     |
| :-----: | :------------------- | :---------------------------------------------------------- |
|  [01]   | None                 | Unhandled exception, unwound                                |
|  [02]   | `["user-unhandled"]` | Exception leaving project code for code without symbols     |
|  [03]   | `["all"]`            | Every throw, caught ones and library throw helpers included |

Readings that differ from other languages:
- `[External Code]` frames stand for runtime and library frames under Just My Code
- `stop: unread, ... 0x80004005` at a stop on `all` -> frame 0 is runtime code: `read` `{of: "frames"}`, then scopes of the first project frame
- Unhandled stop frames read `[Exception] <method>`, unwound, with scopes refused `0x80004005`: `launch` again with `exceptions: ["all"]`
- `$exception` evaluates the exception in flight, and each frame's scope lists it as a local
- `$pid` and `$tid` evaluate in a condition, `$tid == <id>` holding a breakpoint to one thread
- Frames after an `await` run on a thread-pool thread, the awaiting caller absent until its continuation runs: breakpoint in the caller
- `adapter refused: stepOut, ... 0x80004005` in an `async ValueTask` method or async iterator after an `await` -> breakpoint in the caller, `continue`
- `hit: "<n>"` stops from hit `<n>+1` in DNCDbg 1.3.0, which reads no `==`, `>=`, or `%` and stops on every hit given one
- Condition the evaluator refuses -> stop on its first hit, `output: [stderr] Breakpoint error: The condition ... will be removed`, then every hit
- Conditions take a form `evaluate` answers at a stop first
- `evaluate` `{expression: <local>, value}` sets a local, and an `init` property refuses `cannot be assigned to`

Expressions DNCDbg answers and refuses:

| [INDEX] | [FORM]                                                             |   [ANSWER]   | [IN_ITS_PLACE]                      |
| :-----: | :----------------------------------------------------------------- | :----------: | :---------------------------------- |
|  [01]   | Local, member chain, indexer (`items[0].Name`)                     |     Yes      |                                     |
|  [02]   | Instance or extension call (`text.ToUpper()`, `items.First()`)     |     Yes      |                                     |
|  [03]   | Arithmetic, `==` between values, `&&`                              |     Yes      |                                     |
|  [04]   | Static call, each argument of its parameter's exact type           |     Yes      |                                     |
|  [05]   | `new T(<arguments>)`, format specifiers `,h`, `,nq`, `,ac`         |     Yes      |                                     |
|  [06]   | Static call converting an argument (`List<T>` to `IEnumerable<T>`) | `0x80070057` | Instance or extension call          |
|  [07]   | `null` comparison, `is`, cast                                      |      No      | Value the local prints, `GetType()` |
|  [08]   | Lambda, `?:`, `typeof`, `nameof`, `default`, `++`                  |      No      | Expression without them             |
|  [09]   | Enum member by name                                                |      No      | Local holding it                    |

Refused expressions say nothing about the program.

## [07]-[LIVE_READS]

Reads of a live process that stop nothing, through the socket `$TMPDIR/dotnet-diagnostic-<pid>-*-socket` the runtime opens:
- `dotnet-trace ps` lists processes this shell's `TMPDIR` reaches
- `Unable to connect to Process <pid>`, or `<pid>` missing from `dotnet-trace ps` -> `TMPDIR=<folder> <tool>`, with `<folder>` from the target:

```bash
ps eww -o command= -p <pid> | tr ' ' '\n' | rg '^TMPDIR='
```

| [INDEX] | [COMMAND]                                                                              | [ANSWER]                      |
| :-----: | :------------------------------------------------------------------------------------- | :---------------------------- |
|  [01]   | `dotnet-stack report -p <pid>`                                                         | Managed frames of each thread |
|  [02]   | `dotnet-counters collect -p <pid> --format json --duration 00:00:00:10 -o <file>.json` | Runtime rates over 10 seconds |
|  [03]   | `dotnet-trace collect -p <pid> --duration 00:00:00:10 -o <file>.nettrace`              | Sampled stacks                |
|  [04]   | `dotnet-trace report <file>.nettrace topN -n 20`                                       | Methods by exclusive samples  |

- `dotnet-stack` prints running frames alone, never queued work or an awaiting method
- `jq -r '.Events[] | "\(.name) \(.value)"' <file>.json` reads counters (`dotnet.monitor.lock_contentions`, `dotnet.thread_pool.queue.length`)
- `topN` samples every thread, so wait frames rank high and `--inclusive` ranks callers
- Durations take `dd:hh:mm:ss`
- Each command reads a hardened process, as the socket belongs to the runtime

## [08]-[FAILURES]

Readings and the next action:
- `bound` and the stop lands in another file of the same name -> PDB holds absolute paths: build with `ContinuousIntegrationBuild` (`[01]`)
- `bound` and no stop in code that ran -> `read` `{of: "modules"}` names the copy loaded and its PDB, then the document check below
- `pending` in a Release build after an attach -> methods ran optimized before it: held start or `launch`
- `pending, The breakpoint will not currently be hit. No symbols ...` -> module reads `Symbols not found.`, no PDB beside or inside it: build again
- `error: unknown option: <option>` (`xunit.v3`) or `Unknown option '<option>'` (platform) -> runner refused its arguments: `<tests> --help`

Document check of an assembly through `ilspycmd` (`dotnet tool install -g ilspycmd`), every source file it compiled with its SHA-256:

```bash
ilspycmd --dump-pdb --json --disable-updatecheck <dll> | jq -r '.documents[] | "\(.url) \(.hash)"'
shasum -a 256 <file>
```

- Hashes equal -> assembly built from the file as it is
- Hashes differ -> process runs another revision, so its lines bind elsewhere: rebuild, start it again
- No document for the file -> assembly compiled no such file, or carries no symbols

Cleanup beside `tool:debugging`: held starts and held test hosts never attached end by their pid, and dump, trace, counter, and `TestResults` files go.
