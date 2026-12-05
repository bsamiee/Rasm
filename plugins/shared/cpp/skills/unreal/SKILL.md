---
name: unreal
description: "Use when writing code an Unreal Engine module or a library it links compiles, or debugging, rebuilding, or reloading C++, Python, or Blueprint running inside Unreal Engine on macOS, or reading its logs, crash reports, and traces, covering module compiler flags, headless engine runs, native attaches, automation tests, Hot Reload, embedded Python, Blueprint stops, and Unreal Insights"
---

# [CPP_UNREAL]

Covers code an Unreal Editor, commandlet, or automation run executes on a Mac. Use `tool:debugging` for method and sessions, `cpp:debugging` for C++ values and stops, and `python:debugging` for debugpy sessions.

[REFERENCES]:
- [01]-[BLUEPRINT](references/blueprint.md): Blueprint script stops and headless compile checks
- [02]-[CRASH_REPORTING](references/crash-reporting.md): Assertion log lines, crash folders, and module symbols
- [03]-[UNREAL_INSIGHTS](references/unreal-insights.md): Trace recording and export
- [04]-[MODEL_CONTEXT_PROTOCOL](references/model-context-protocol.md): Epic's editor server and its toolsets
- [05]-[THIRD_PARTY_LIBRARIES](references/third-party-libraries.md): Compiler flags a library linked into a module matches

## [01]-[ROUTES]

| [INDEX] | [QUESTION]                                   | [ROUTE]                                      |
| :-----: | :------------------------------------------- | :------------------------------------------- |
|  [01]   | Wrong value or path in a C++ module          | `[02]`, then `[04]`                          |
|  [02]   | `check`, `ensure`, fatal log, or crash       | `references/crash-reporting.md`, then `[04]` |
|  [03]   | Failing automation test                      | `[03]` row [02], then `[04]`                 |
|  [04]   | Python running in the editor                 | `[05]`                                       |
|  [05]   | Blueprint runtime error or wrong script path | `references/blueprint.md`                    |
|  [06]   | Hitch, slow frame, memory growth             | `references/unreal-insights.md`              |
|  [07]   | Edited C++ in a running editor               | `[06]`                                       |
|  [08]   | Library a module links                       | `references/third-party-libraries.md`        |

## [02]-[BUILDS]

`<engine>` is the `Engine` folder of an install a project's `EngineAssociation` names, `/Users/Shared/Epic Games/UE_<major.minor>/Engine` for a Launcher install. Development compiles project modules at `-O3` and DebugGame at `-O0`, so locals read in a DebugGame build:

```bash
"<engine>/Build/BatchFiles/RunUBT.sh" -TargetType=Editor Mac DebugGame -Project="<uproject>" -WaitMutex
```

Development editors compile each module an `Item` names at `-O0`, read from `<project>/Saved/UnrealBuildTool/BuildConfiguration.xml`:

```xml
<Configuration xmlns="https://www.unrealengine.com/BuildConfiguration">
    <ModuleConfiguration>
        <DisableOptimizeCode>
            <Item>Inventory</Item>
        </DisableOptimizeCode>
    </ModuleConfiguration>
</Configuration>
```

One function compiles at `-O0` in any configuration through macros:
- `UE_DISABLE_OPTIMIZATION` before it and `UE_ENABLE_OPTIMIZATION` after it, which builds under `UE_CHECK_DISABLE_OPTIMIZATION` refuse
- `UE_DISABLE_OPTIMIZATION_SHIP` and `UE_ENABLE_OPTIMIZATION_SHIP` are the forms committed code keeps
- `PRAGMA_DISABLE_OPTIMIZATION` is deprecated

Module sources compile as Objective-C++ under manual reference counting, so a source written for ARC (an ARC `#error` guard, `__bridge_retained`) builds once its module sets the rules the engine's own ARC modules set:

```csharp
bEnableObjCAutomaticReferenceCounting = true;
PCHUsage = PCHUsageMode.NoPCHs;
```

- ARC beside a shared precompiled header fails every source with `Objective-C automated reference counting was disabled in precompiled file`
- Both rules apply to every source of the module, its C++ sources included

Foundation imported after an engine header fails with `definition of type 'FVector' conflicts with type alias`, as CarbonCore declares its own `FVector`, and the engine's wrapper around the import clears it:

```objcpp
#pragma push_macro("FVector")
#define FVector FVectorWorkaround
#import <Foundation/Foundation.h>
#undef FVector
#pragma pop_macro("FVector")
```

Engine frames read no locals and answer `debug map object file "/Users/build/..." containing debug info does not exist` until the Launcher option Editor symbols for debugging installs engine symbols.

Launcher installs sign `.app` editors ad hoc with `com.apple.security.get-task-allow` and `-Cmd` binaries ad hoc with no hardened runtime, so each takes an attach as installed.

## [03]-[RUNS]

Headless runs take the `-Cmd` binary of a build's configuration, `UnrealEditor-Cmd` for Development, and open no window:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Mac-DebugGame-Cmd" "<uproject>" <arguments> -unattended -nullrhi -nosplash -stdout -abslog="<file.log>" \
    "-ini:EditorSettings:[/Script/UnrealEd.CrashReportsPrivacySettings]:bSendUnattendedBugReports=False"
```

- `bSendUnattendedBugReports=False` keeps every ensure, and each crash of an unattended run or automation test, from sending a report to Epic
- Same setting starts `zenserver`, the engine's cache server, with `--no-sentry`, which turns off its own crash reporter
- Runs without `-unattended`, commandlets included, open CrashReportClient's window on a crash
- `-abslog` takes a name ending `.log` or `.txt` alone, and editors log to `~/Library/Logs/Unreal Engine/<project>Editor/<project>.log` without it
- Omit `-nullrhi` when reproducing a rendering defect

`<arguments>` decides the run:

| [INDEX] | [ARGUMENTS]                                   | [RUN]                         | [EXIT_STATUS]                                |
| :-----: | :-------------------------------------------- | :---------------------------- | :------------------------------------------- |
|  [01]   | `-run=<commandlet>`                           | Commandlet                    | `Main`'s value or 1 for logged errors        |
|  [02]   | `-ExecCmds="Automation RunTests <test>;Quit"` | Automation test               | Nonzero for test or selection failures       |
|  [03]   | None                                          | Editor serving `[05]` and MCP | 0 after `unreal.SystemLibrary.quit_editor()` |

- Unless `UseCommandletResultAsExitCode` is set, logged errors change a zero commandlet result to 1
- Check `Test Completed. Result={<result>} Name={<name>} Path={<test>}` for the intended test and read its errors in the log
- `No automation tests matched` means the filter ran no tests
- `-ExecCmds` splits console commands at commas, and `;` outside `Automation RunTests` joins its neighbors into one unknown command
- Remote execution, MCP, and console commands run on the game thread, so a running Python call or a debugger stop holds every other answer
- Calls that reach a debugger stop run from a background task, as the stop holds them until `resume`

## [04]-[NATIVE]

Attach by PID to preserve a running editor. If launch under LLDB stops in unrelated Python initialization, start normally and attach after initialization:
1. Start a run of `[03]` as background task `echo $$; exec <run>`, which prints the engine's PID, with `-WaitForDebuggerNoBreak` for startup code
2. `session` attaches with breakpoints, which bind at once in loaded modules and in others as they load:

    ```json
    {
        "action": "attach",
        "language": "cpp",
        "pid": <pid>,
        "breakpoints": [{ "function": "<Class>::<Method>" }],
        "settings": {
            "initCommands": [
                "command script import \"<engine>/Extras/LLDBDataFormatters/UEDataFormatters_2ByteChars.py\"",
                "type summary delete -w UEDataFormatters FName$"
            ]
        }
    }
    ```

3. Remote execution calls the code under test, and startup code runs once the attach ends the engine's wait
4. Use `resume` with `action: "wait"` to read the next stop

- PIDs found by process name can belong to another editor, which step 1's shell rules out
- `-WaitForDebugger` -> `EXC_BREAKPOINT` stop in `GuardedMain` once attached, which `continue` passes
- Editor with a window -> `<engine>/Binaries/Mac/UnrealEditor-Mac-DebugGame.app/Contents/MacOS/UnrealEditor-Mac-DebugGame`

`UEDataFormatters_2ByteChars.py` formats `FString`, `TArray`, `TMap`, and `TSet`, as `TCHAR` is `char16_t` on a Mac. Its `FName` summary recurses to Python's limit on every name without engine symbols, so step 2 deletes it.

At an assertion stop, read the failed expression and caller before resuming:
- `EXC_BREAKPOINT` on a `check` or `checkf` line -> failed check, which can continue under the debugger and later exit 0
- `EXC_BREAKPOINT` on an `ensure` line or inside its lambda -> failed ensure, which can log `Ensure condition failed` and continue

Engine types read through repl commands:
- `FName` -> `expression -- <name>.ToString()` prints its text and number (`Invoice_6`), and `*<name>.ToString()` stops on `EXC_BREAKPOINT`
- `FName` `Number` fields hold one above the printed suffix, so code names `Slot_<n>` as `FName(TEXT("Slot"), NAME_EXTERNAL_TO_INTERNAL(<n>))`
- `TMap` or `TSet` element -> `frame variable -L <container>[<i>].<member>` prints an address, read by `expression -- ((<Type>*)<address>)-><call>`
- `UObject` -> `expression -- <object>->GetPathName(nullptr)`, as LLDB passes no default argument and refuses `GetFullName()`
- Formatted `TArray` -> `frame variable <array>` lists element labels after `AllocatorInstance`, `ArrayNum`, and `ArrayMax`
- With the default allocator, read a `TArray` element with `expression -- ((<Element>*)<array>.AllocatorInstance.Data)[<i>]`

## [05]-[PYTHON]

Isolate Interpreter Environment is enabled by default (`sys.flags.isolated` is 1). In that mode CPython ignores `PYTHONPATH` and reads `UE_PYTHONPATH` and `AdditionalPaths` from the Python settings.

Remote execution runs Python in an initialized editor, headless or with a window. Commandlets run scripts through their own arguments. Enable remote execution in `Config/DefaultEngine.ini`.

```ini
[/Script/PythonScriptPlugin.PythonScriptPluginSettings]
bRemoteExecution=True
```

Command lines set the same values:

```text
"-ini:Engine:[/Script/PythonScriptPlugin.PythonScriptPluginSettings]:bRemoteExecution=True"
```

- Clients find editors by UDP multicast on `239.0.0.1:6766`, and a chosen editor connects back to the client's TCP `127.0.0.1:6776`
- Editor `RemoteExecutionMulticastBindAddress` and client `multicast_bind_address` default to `127.0.0.1` and must match
- `0.0.0.0` selects all interfaces and requires a working multicast route
- Editors answer once their log prints `LogInit: Display: Engine is initialized`, as the core ticker serves remote execution
- `unreal.SystemLibrary.execute_console_command(None, "<command>")` runs a console command, and its output goes to the log alone

After engine initialization, clients import the engine's `remote_execution` module and select one editor by its absolute project folder:

```python
import sys
import time

sys.path.insert(0, "<engine>/Plugins/Experimental/PythonScriptPlugin/Content/Python")
import remote_execution

client = remote_execution.RemoteExecution(remote_execution.RemoteExecutionConfig())
project_root = "<project>".rstrip("/")
try:
    client.start()
    deadline = time.monotonic() + 10
    while True:
        nodes = [node for node in client.remote_nodes if node.get("project_root", "").rstrip("/") == project_root]
        if nodes or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    if len(nodes) != 1:
        raise RuntimeError(f"Expected one editor for {project_root}, found {len(nodes)}")
    client.open_command_connection(nodes[0]["node_id"])
    print(client.run_command("<code or script path>", raise_on_failure=True))
finally:
    client.stop()
```

`run_command` waits for the code to end and returns `{'success': ..., 'command': ..., 'result': ..., 'output': [{'type': ..., 'output': ...}]}`, with printed output in `Info` rows and standard error in `Error` rows.

Install `debugpy` for the editor's interpreter.

```bash
uv pip install --target <dir> --python "<engine>/Binaries/ThirdParty/Python3/Mac/bin/python3" debugpy
```

Open a debugpy listener from an editor script.

```python
import sys

sys.path.insert(0, "<dir>")
import debugpy
import unreal

debugpy.configure(python=unreal.get_interpreter_executable_path(), subProcess=False)
debugpy.listen(("127.0.0.1", <port>))
```

Attach with `session` after debugpy opens the listener.

```json
{"action": "attach", "language": "python", "address": "127.0.0.1:<port>",
 "breakpoints": [{"file": "<absolute script path>", "statement": "<text of the line>"}]}
```

In a running editor, launch the listener through remote execution, attach, then run the target script by path.

For editor startup, enable Python Editor Script Plugin and Editor Scripting Utilities. Save the listener as `<startup.py>` and append the code below.

```python
import runpy

debugpy.wait_for_client()
runpy.run_path("<absolute script path>", run_name="__main__")
```

Add `-ExecutePythonScript="<startup.py>"` to a headless launch. Attach when debugpy listens. The editor quits when the script returns. [Epic's Python launch arguments](https://dev.epicgames.com/documentation/unreal-engine/scripting-the-unreal-editor-using-python?application_version=5.8)

- `debugpy_unreal.start()` blocks the editor in `wait_for_client()` on its calling thread
- `debugpy_unreal.install_debugpy()` runs `pip` into engine folders
- Frozen-modules notices of debugpy log as `LogPython: Error` rows, which change no breakpoint and exit a commandlet 1

## [06]-[HOT_RELOAD]

Edited C++ reaches a running editor through Hot Reload, as Live Coding builds for Windows alone:
1. Remote execution runs console `Module Recompile <module>`, which links a dylib numbered `-<NNNN>` after the module name and loads it
2. Log lines `Reloading module <module> after successful compile` and `Reload/Re-instancing Complete` confirm the load
3. Remote execution calls the changed function, and its new result proves new code runs

- Function bodies, new `UFUNCTION`s, and new `UPROPERTY` members reload, and a new member re-instances each object of its class
- `Module Recompile` builds and loads on the game thread, so its remote execution call returns once a new module runs
- Reloaded modules keep their automation tests' first build, logging `Failed to register test ... already registered`, so test edits take a restart
- Shell builds while an `.app` editor runs write numbered files that editor reloads, unless they pass `-NoHotReload`
- Shell builds while a `-Cmd` or `-unattended` editor runs delete its numbered files and relink its module file, and the editor keeps its old code

## [07]-[CLEANUP]

Engine runs write under `~/Library/Application Support/Epic/`, and a finished task removes what its runs added:

| [INDEX] | [PATH]                                                                 | [ADDED]                          |
| :-----: | :--------------------------------------------------------------------- | :------------------------------- |
|  [01]   | `UnrealEngine/Editor/ProjectEditorRecords.json`                        | Entry per project                |
|  [02]   | `UnrealEngine/<major.minor>/Saved/Config/MacEditor/EditorSettings.ini` | `RecentlyOpenedProjectFiles` row |
|  [03]   | `UnrealBuildTool/`                                                     | Build logs and traces            |
|  [04]   | `<path>_Intermediate_AssetRegistryCacheLock`                           | Lock file per project            |

- `<path>` spells the project folder from the engine's binaries folder, each `.` and `/` as `_`
- Each UnrealBuildTool start, editor starts included, moves `Trace.uba` to a `-backup-<time>` copy and deletes all but the newest 10
- Editor starts write `AutoSDKInfo` logs to `~/Library/Logs/Unreal Engine/<project>Editor/` under `-abslog` too, and `/private/tmp/Zen_<pid>_Startup`
- `UnrealEngine/Common/Zen/Data` caches derived data every project shares, and stays
