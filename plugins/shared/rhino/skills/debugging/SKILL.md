---
name: debugging
description: "Use when code running inside Rhino on macOS misbehaves and its cause is unproven (wrong value, hang, crash, breakpoint that never stops, refused attach), covering plug-in and Grasshopper 2 attaches, C# and Python 3 scripts, native stops, Rhino-hosted tests, triggers, logs, and re-signing"
---

# [RHINO_DEBUGGING]

Covers code Rhino 9 for Mac runs: compiled plug-ins and Grasshopper 2 components on Rhino's bundled .NET, RhinoCode C# and Python 3 scripts, native libraries a plug-in loads, and tests booting Rhino on its .NET host. Use `tool:debugging` for the method and session answers. Use `dotnet:debugging` for PDB document paths, DNCDbg readings, and `dotnet-*` diagnostics. Use `python:debugging` for debugpy. Use `rhino:host` for `rhino-mcp-platform` tools and launching or quitting Rhino. Use `rhino:testing` for the test host and its runs.

[REFERENCES]:
- [01]-[SCRIPTS](references/scripts.md): RhinoCode C# and Python 3 scripts and Grasshopper 2 script components
- [02]-[TESTS](references/tests.md): Test processes booting Rhino on its .NET host

## [01]-[GATE]

Facts read before a session, in order:
1. `defaults read "/Applications/Rhino 9.app/Contents/Info" CFBundleVersion` prints the build every later fact holds for
2. `codesign -d --entitlements - "/Applications/Rhino 9.app"` lists Rhino's entitlements
    - No `com.apple.security.get-task-allow` -> McNeel's signature, and native code in Rhino takes `[05]`
    - `get-task-allow` true -> Rhino already permits native attach
3. `defaults read com.mcneel.rhinoceros.9 MRKeepDebuggableAfterUpdate` reads Rhino's re-sign preference
    - `1` -> Rhino's next launch offers to re-sign itself
4. `pgrep -x Rhinoceros` prints `<pid>`, the process each route takes
    - More than one PID -> match the target process to its slot
    - No line -> launch Rhino through `rhino:host`
    - Wait for `list_slots` to name `<pid>` before calling tools that can spawn a second Rhino

Rhino's process facts:
- `<rhcore>` is the Resources folder `rhino:host` names, and `<rhcore>/dotnet/arm64` holds the .NET Rhino runs managed code on
- McNeel's hardened Rhino refuses `lldb -p`, `dotnet-dump collect`, and `createdump`, including under `sudo`
- DNCDbg, debugpy, and `dotnet-stack` attach to McNeel-signed Rhino
- `<rhcore>/dotnet/arm64/dotnet` carries `get-task-allow` and supports LLDB
- Variables reach Rhino at launch alone, with Rhino quit: `open -g -a "Rhino 9" --env <NAME>=<value> --args -nosplash`
- Rhino disables metadata updates and keeps plug-in assemblies loaded, so changed plug-in code takes a restart
- RhinoCommon, Grasshopper 2, and RhinoCode PDBs reference McNeel's private repositories, leaving their source unavailable
- Modules loaded before an attach stop as Debug builds alone, and modules loading after it run unoptimized and stop, Release builds included

## [02]-[ROUTES]

One route per kind of code, by the `language` its `session` call takes:

| [INDEX] | [CODE]                                          | [LANGUAGE]      | [ROUTE]                          |
| :-----: | :---------------------------------------------- | :-------------- | :------------------------------- |
|  [01]   | Compiled plug-in, Grasshopper 2 component       | `dotnet`        | `[03]`, `[04]`                   |
|  [02]   | C# script, Grasshopper 2 C# script component    | `dotnet`        | [SCRIPTS](references/scripts.md) |
|  [03]   | Python 3 script, Grasshopper 2 Python component | `python`        | [SCRIPTS](references/scripts.md) |
|  [04]   | Native library or C++ SDK plug-in in Rhino      | `cpp`           | `[05]`                           |
|  [05]   | Test booting Rhino                              | `dotnet`, `cpp` | [TESTS](references/tests.md)     |
|  [06]   | Live hang, crash report, logs                   | None            | `[06]`                           |

IronPython 2 scripts (`#! python2`) take the Script Editor's own debugger, opened by `-_ScriptEditor _Open "<script>"`.

## [03]-[SESSION]

Triggers run from `run_csharp`, scheduled after its call returns, as a stop pauses every thread of Rhino, its MCP server included:

```csharp
System.Threading.Tasks.Task.Delay(500).ContinueWith(_ => Rhino.RhinoApp.InvokeOnUiThread((Action)(() => <call reaching the code>)));
```

Trigger forms by code:
- Code free of Rhino's UI thread -> `System.Threading.Tasks.Task.Run(() => <call>)` in place of the scheduled call
- Plug-in not loaded yet -> `Rhino.PlugIns.PlugIn.LoadPlugIn(<guid>)` opens the scheduled call
- Command -> `run_command` holds its call until the stop resumes, so `resume` `wait` runs beside it
- Code running while Rhino starts -> launch with `DOTNET_DefaultDiagnosticPortSuspend=1`, which holds the runtime until the attach resumes it

Compiled plug-in sessions run in order:
1. `session` `attach` with language `dotnet`, `<pid>`, and `function` `<Namespace.Type.Method>` answers `state: running`
    - Library code more than one loaded plug-in carries -> `function`, as DNCDbg binds a line in one module alone
    - Confirm the slot answers a read before sending a trigger, as the attach can leave its listener unresponsive
2. Trigger in its form above
3. `resume` `wait` answers the stop, and no `rhino-mcp-platform` call answers until a `resume` runs Rhino on
4. Evaluations read values alone, as an expression runs methods inside Rhino and one that times out goes on running there

## [04]-[GRASSHOPPER]

Compiled Grasshopper 2 components take `[03]` with their own trigger and reads:
- Start solves on Rhino's UI thread using `<document>.Solution.Start(<token>, SolutionMode.Headless)`, which returns `Task<Solution>`
- `Grasshopper2.UI.Editor.Instance.Canvas.Document` is the open canvas's document
- Use the scheduled trigger in `[03]` for breakpoints, as `g2_solve_canvas` cancels after 60 seconds even when stopped
- Results read `Solution.Phase`, then each component's `State.Phase`, `State.Data.Messages`, and `State.FaultException`
- `PluginServer.State` failures and command `GH2Plugins` list each plug-in that failed to load, with kind and reason
- Autosave calls a component's `Store` after edits, so a breakpoint there takes a condition
- Grasshopper 2 keeps a plug-in assembly loaded until Rhino quits

## [05]-[NATIVE]

Native code in Rhino needs `get-task-allow`, which a re-sign alone gives, while code a test reaches takes [TESTS](references/tests.md) with none:
1. User approves a re-sign before it runs, as the first ad hoc launch turns Full Disk Access off and restoring McNeel's signature leaves it off
2. With Rhino quit, use `cp -c` to save the bundle's `Contents/MacOS/Rhinoceros` and `Contents/_CodeSignature/CodeResources` to scratch
3. `run_command` `TestKeepDebuggable`, then quit and launch Rhino, whose prompt "Make This Rhino Debuggable?" takes `Re-sign and Restart`
    - Relaunched Rhino opens its old arguments as files -> quit it and launch again
4. `codesign -d --entitlements - "/Applications/Rhino 9.app"` lists `get-task-allow`
5. Rhino launches with `PAL_MachExceptionMode=2`, as CoreCLR otherwise takes LLDB's stop at a library load and Rhino hangs in `dlopen`
6. `session` `attach` with language `cpp`, `<pid>`, and the settings below to pass CoreCLR's thread suspension signal
7. `breakpoints` by the absolute path of the source file, or `function` for an exported entry
8. Trigger in the scheduled form of `[03]`, then `resume` `wait`

```json
{"postRunCommands": ["process handle SIGUSR1 -p true -s false -n false"]}
```

Native rules in Rhino:
- `PAL_MachExceptionMode=2` turns Rhino's managed debugger off, so a managed and a native session each take a launch of their own
- Function stops in an optimized library can land in an inlined callee holding no locals
- Re-signed copies keep signing identifier `com.mcneel.rhinoceros.9`, as Rhino calls `_Exit(1)` at launch under any other
- Restore both signed files and the prior `MRKeepDebuggableAfterUpdate` preference with Rhino quit
- Verify with `codesign --verify --strict "/Applications/Rhino 9.app"`, then restore the prior Full Disk Access setting

## [06]-[EVIDENCE]

Reads that stop nothing:
- `dotnet-stack report -p <pid>`, `dotnet-trace`, and `dotnet-counters` read McNeel-signed Rhino
- `xcrun crashlog --mode batch <report>` names native frames in `~/Library/Logs/DiagnosticReports/Rhinoceros-<time>.ips`
- `RhMacSignalHandler` in a crashed thread is Rhino's abort path and names no cause, so each frame below it is read
- `log show --predicate 'subsystem == "com.mcneel.rhinoceros"' --last 30m --style compact` prints recent command and plug-in lines
- `~/.rhinocode/logs/rhinocode_<pid>` holds RhinoCode's server and script events of one Rhino process
- `~/Library/Application Support/Grasshopper2/Diagnostics/*.ghlog` holds binary logs
- Read entries with `run_csharp` using `#r "Grasshopper2.dll"` and `Grasshopper2.Diagnostics.Logger.Diagnostics("<file>")`
- `~/Documents/RhinoDebugMessages.txt` holds Rhino's native debug lines once command `TestEnableDebugLogging` turned them on
- Print `Rhino.RhinoApp.CommandHistoryWindowText` with `run_csharp` for command history beyond the last `run_command` call

## [07]-[BRANCHES]

Readings in Rhino, meaning, action:
- MCP timeout or `TaskCanceledException` while stopped -> `resume` `wait`, then `continue`
- MCP timeout with `state: running` -> detach and repeat the read. A recovered listener identifies a live attach failure
- `bound` with no stop in library code -> a copy in another loaded plug-in holds the line -> `function` breakpoint
- `You are debugging a Release build of <assembly>` -> use a Debug build or attach before loading the assembly
- Native stop on `SIGUSR1` -> `repl` `process handle SIGUSR1 -p true -s false -n false`, then `resume` `continue`
- Unexpected "Make This Rhino Debuggable?" -> dismiss the prompt and read `MRKeepDebuggableAfterUpdate`
- License prompt in a second task Rhino -> close the task instance and use the licensed instance when it is available
- `g2_solve_canvas` answers `Completed` while objects hold no data -> its 60-second limit cancelled its solve -> solve in the form of `[04]`
- Adapter death during a stop -> Rhino's runtime stays suspended, and `dotnet-stack` and a new attach time out -> force quit Rhino and launch again

## [08]-[PROOF]

Fix and proof, in order:
1. `session` `detach`, then Rhino quit, as a loaded plug-in stays loaded
2. Debug build of a fix installed, Rhino launched, same attach and trigger: a value that was wrong reads right at its breakpoint
3. Same trigger with no session, its result read through `rhino-mcp-platform`
4. Covering tests through `rhino:testing`

Restore any signing changes through `[05]`, delete scratch copies and logs, and quit task instances. A child such as RhinoCycles' kernel compiler inherits `DOTNET_DefaultDiagnosticPortSuspend` and can stay held after Rhino exits. End that task's held children by PID. Reports add `Rhino:` with the build and `Signature:` as McNeel's or re-signed.
