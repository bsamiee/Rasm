---
name: debugging
description: "Use when code running inside Rhino on macOS misbehaves and its cause is unproven (wrong value, hang, crash, breakpoint that never stops, refused attach), covering plug-in and Grasshopper 2 attaches, C# and Python 3 scripts, native stops, Rhino-hosted tests, triggers, logs, and re-signing"
---

# [RHINO_DEBUGGING]

Covers code Rhino 9 for Mac runs: compiled plug-ins and Grasshopper 2 components on Rhino's bundled .NET, RhinoCode C# and Python 3 scripts, native libraries a plug-in loads, and tests booting Rhino on its .NET host. Use `tool:debugging` for the debugging method and the `debugger` server's calls. Use `dotnet:debugging` for PDB document paths, DNCDbg readings, and `dotnet-*` diagnostics. Use `python:debugging` for debugpy. Use `rhino:host` for `rhino-mcp-platform` tools and launching or quitting Rhino. Use `rhino:testing` for the test host and its runs.

[REFERENCES]:
- [01]-[SCRIPTS](references/scripts.md): RhinoCode C# and Python 3 scripts and Grasshopper 2 script components
- [02]-[TESTS](references/tests.md): Test processes booting Rhino on its .NET host

## [01]-[GATE]

Facts read before a session, in order:
1. `defaults read "/Applications/Rhino 9.app/Contents/Info" CFBundleVersion` prints the build every later fact holds for
2. `codesign -d --entitlements - "/Applications/Rhino 9.app"` lists Rhino's entitlements
    - No `com.apple.security.get-task-allow` -> McNeel's signature, and native code in Rhino takes `[05]`
    - `get-task-allow` listed -> an earlier re-sign stands, and `[05]` restores McNeel's signature after the session
3. `defaults read com.mcneel.rhinoceros.9 MRKeepDebuggableAfterUpdate` answers that the pair does not exist
    - `1` -> Rhino's next launch offers to re-sign itself: `defaults delete com.mcneel.rhinoceros.9 MRKeepDebuggableAfterUpdate` with Rhino quit
4. `pgrep -x Rhinoceros` prints `<pid>`, the process each route takes
    - More than one line -> quit each Rhino the task did not open, as Rhinos on one Cloud Zoo license raise a license prompt in each
    - No line -> launch Rhino, then wait until `list_slots` names `<pid>` before any other `rhino-mcp-platform` call, as an earlier call spawns a second Rhino

Rhino's process facts:
- `<rhcore>` is the Resources folder `rhino:host` names, and `<rhcore>/dotnet/arm64` holds the .NET Rhino runs managed code on
- McNeel signs Rhino hardened without `get-task-allow`, so `lldb -p`, `dotnet-dump collect`, and `createdump` are refused, `sudo` included, while DNCDbg, debugpy, and `dotnet-stack` attach
- `<rhcore>/dotnet/arm64/dotnet` holds `get-task-allow`, `com.apple.security.cs.debugger`, `allow-dyld-environment-variables`, and `disable-library-validation`, so a process it runs takes LLDB with no re-sign
- Variables reach Rhino at launch alone, with Rhino quit: `open -g -a "Rhino 9" --env <NAME>=<value> --args -nosplash`
- Rhino's runtime configurations set `System.Reflection.Metadata.MetadataUpdater.IsSupported` false and Rhino unloads no plug-in, so changed code takes a quit and a launch
- PDBs of RhinoCommon, Grasshopper 2, and RhinoCode in `<rhcore>` name SourceLink URLs of McNeel's private repositories, so their frames show no source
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
1. `session` `{"action":"attach","language":"dotnet","pid":<pid>,"functions":[{"name":"<Namespace.Type.Method>"}]}` answers `state: running`
    - Line breakpoints in `breakpoints` take `file` in the PDB document form `dotnet:debugging` gives
    - Library code more than one loaded plug-in carries -> `functions`, as DNCDbg binds a line in one module alone
2. Trigger in its form above
3. `resume` `{"action":"wait","wait_seconds":<seconds>}` answers the stop, and no `rhino-mcp-platform` call answers until a `resume` runs Rhino on
4. Evaluations read values alone, as an expression runs methods inside Rhino and one that times out goes on running there
5. `session` `{"action":"detach"}` clears every breakpoint and answers `program: running`, which a `rhino-mcp-platform` call that answers proves

## [04]-[GRASSHOPPER]

Compiled Grasshopper 2 components take `[03]` with their own trigger and reads:
- Solves start on Rhino's UI thread in the scheduled form of `[03]`, `<document>.Solution.Start(<token>, SolutionMode.Headless)` returning `Task<Solution>`
- `Grasshopper2.UI.Editor.Instance.Canvas.Document` is the open canvas's document
- `g2_solve_canvas` cancels its solve after 60 seconds, a stop included, and reports `Completed` without reading the solution's phase, so no breakpoint stays armed through it
- Results read `Solution.Phase`, then each component's `State.Phase`, `State.Data.Messages`, and `State.FaultException`
- `PluginServer.State` failures and command `GH2Plugins` list each plug-in that failed to load, with kind and reason
- Autosave calls a component's `Store` after edits, so a breakpoint there takes a condition
- Grasshopper 2 keeps a plug-in assembly loaded until Rhino quits

## [05]-[NATIVE]

Native code in Rhino needs `get-task-allow`, which a re-sign alone gives, while code a test reaches takes [TESTS](references/tests.md) with none:
1. User approves a re-sign before it runs, as the first ad hoc launch turns Full Disk Access off and restoring McNeel's signature leaves it off
2. With Rhino quit, `cp -c "/Applications/Rhino 9.app/Contents/MacOS/Rhinoceros" "/Applications/Rhino 9.app/Contents/_CodeSignature/CodeResources" <scratch>/` keeps McNeel's signed files
3. `run_command` `TestKeepDebuggable`, then quit and launch Rhino, whose prompt "Make This Rhino Debuggable?" takes `Re-sign and Restart`
    - Relaunched Rhino opens its old arguments as files -> quit it and launch again
4. `codesign -d --entitlements - "/Applications/Rhino 9.app"` lists `get-task-allow`
5. Rhino launches with `PAL_MachExceptionMode=2`, as CoreCLR otherwise takes LLDB's stop at a library load and Rhino hangs in `dlopen`
6. `session` `{"action":"attach","language":"cpp","pid":<pid>,"settings":{"postRunCommands":["process handle SIGUSR1 -p true -s false -n false"]}}`, as CoreCLR suspends threads with `SIGUSR1` and each signal otherwise stops Rhino
7. `breakpoints` by the absolute path of the source file, or `functions` for an exported entry
8. Trigger in the scheduled form of `[03]`, then `resume` `wait`

Native rules in Rhino:
- `PAL_MachExceptionMode=2` turns Rhino's managed debugger off, so a managed and a native session each take a launch of their own
- Function stops in an optimized library can land in an inlined callee holding no locals
- Re-signed copies keep signing identifier `com.mcneel.rhinoceros.9`, as Rhino calls `_Exit(1)` at launch under any other
- Restore with Rhino quit: `MRKeepDebuggableAfterUpdate` deleted, both copies back in place, `codesign --verify --strict "/Applications/Rhino 9.app"` silent, then Full Disk Access switched on in System Settings

## [06]-[EVIDENCE]

Reads that stop nothing:
- `dotnet-stack report -p <pid>`, `dotnet-trace`, and `dotnet-counters` read McNeel-signed Rhino
- Crash reports sit in `~/Library/Logs/DiagnosticReports/Rhinoceros-<time>.ips`, `xcrun crashlog --mode batch <report>` names native frames, and managed frames stay addresses
- `RhMacSignalHandler` in a crashed thread is Rhino's abort path and names no cause, so each frame below it is read
- `log show --predicate 'subsystem == "com.mcneel.rhinoceros"' --last 30m --style compact` prints commands, plug-in loads, and command window lines, and keeps recent lines alone
- `~/.rhinocode/logs/rhinocode_<pid>` holds RhinoCode's server and script events of one Rhino process
- `~/Library/Application Support/Grasshopper2/Diagnostics/*.ghlog` is binary, read by `run_csharp` with `#r "Grasshopper2.dll"` printing each entry of `Grasshopper2.Diagnostics.Logger.Diagnostics("<file>")`
- `~/Documents/RhinoDebugMessages.txt` holds Rhino's native debug lines once command `TestEnableDebugLogging` turned them on
- `run_csharp` printing `Rhino.RhinoApp.CommandHistoryWindowText` through `Console.WriteLine` gives each command line of the session, as `run_command` turns `CommandWindowCaptureEnabled` off when it ends

## [07]-[BRANCHES]

Readings in Rhino, meaning, action:
- `rhino-mcp-platform` call times out, or `run_csharp` fails with `TaskCanceledException` -> a session holds Rhino stopped -> `resume` `wait`, then `continue`
- `bound` with no stop in library code -> a copy in another loaded plug-in holds the line -> `functions` breakpoint
- `You are debugging a Release build of <assembly>` in `read` `of: output` -> it loaded before the attach and stops nowhere -> Debug build installed, or a startup trigger
- Native stop on `SIGUSR1` -> the attach lacked its `process handle` line -> `evaluate` `{"context":"repl","expression":"process handle SIGUSR1 -p true -s false -n false"}`, then `resume` `continue`
- "Make This Rhino Debuggable?" at a launch the task did not ask for -> `MRKeepDebuggableAfterUpdate` is set -> close it without re-signing, then gate step 3
- License prompt in a Rhino -> another Rhino holds its Cloud Zoo license -> quit each Rhino the task did not open
- `g2_solve_canvas` answers `Completed` while objects hold no data -> its 60-second limit cancelled its solve -> solve in the form of `[04]`
- `adapter died, the target left suspended at its stop` -> Rhino's runtime stays suspended, and `dotnet-stack` and a new attach time out -> force quit Rhino and launch again

## [08]-[PROOF]

Fix and proof, in order:
1. `session` `detach`, then Rhino quit, as a loaded plug-in stays loaded
2. Debug build of a fix installed, Rhino launched, same attach and trigger: a value that was wrong reads right at its breakpoint
3. Same trigger with no session, its result read through `rhino-mcp-platform`
4. Covering tests through `rhino:testing`

Cleanup beside `tool:debugging`: `MRKeepDebuggableAfterUpdate` deleted, McNeel's signature restored by `[05]`, scratch copies and logs deleted, each Rhino the task opened quit, and each .NET process a Rhino held by `DOTNET_DefaultDiagnosticPortSuspend` started (RhinoCycles' kernel compiler) ended by its pid, as each inherits it and waits. Reports add `Rhino:` with the build of gate step 1 and `Signature:` as McNeel's or re-signed.
