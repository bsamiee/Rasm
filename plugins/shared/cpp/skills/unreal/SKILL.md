---
name: unreal
description: "Use when writing, building, reloading, or debugging Unreal Engine modules and their native dependencies on macOS, including headless automation, embedded Python, Blueprint stops, crash reports, and Unreal Insights"
---

# [CPP_UNREAL]

Use `tool:tool-debugging` for debugger sessions, `cpp:cpp-debugging` for C++ values and stops, and `python:python-debugging` for debugpy.

[REFERENCES]:
- [01]-[BLUEPRINT](references/blueprint.md): Blueprint script stops and headless compile checks
- [02]-[CRASH_REPORTING](references/crash-reporting.md): Assertion log lines, crash folders, and module symbols
- [03]-[UNREAL_INSIGHTS](references/unreal-insights.md): Trace recording and export
- [04]-[MODEL_CONTEXT_PROTOCOL](references/model-context-protocol.md): Epic's editor server and its toolsets
- [05]-[THIRD_PARTY_LIBRARIES](references/third-party-libraries.md): Compiler flags a library linked into a module matches

## [01]-[MODULES]

In the module's `.Build.cs`, put dependencies needed by public headers in `PublicDependencyModuleNames` and implementation-only dependencies in `PrivateDependencyModuleNames`. Keep the `.generated.h` include last in a reflected header.

On macOS, UBT compiles C++ sources as Objective-C++. For a module that needs ARC, set these rules to avoid a shared PCH built with manual reference counting:

```csharp
bEnableObjCAutomaticReferenceCounting = true;
PCHUsage = PCHUsageMode.NoPCHs;
```

Include `Mac/MacSystemIncludes.h` for Apple system headers. It imports Cocoa under Objective-C++ and isolates CarbonCore's conflicting `FVector` declaration.

## [02]-[BUILDS]

`<engine>` is the `Engine` folder of an install a project's `EngineAssociation` names, `/Users/Shared/Epic Games/UE_<major.minor>/Engine` for a Launcher install. Build DebugGame to inspect project module locals while retaining Development engine modules:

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

One function compiles without optimization through macros:
- `UE_DISABLE_OPTIMIZATION` before it and `UE_ENABLE_OPTIMIZATION` after it, which builds under `UE_CHECK_DISABLE_OPTIMIZATION` refuse
- `UE_DISABLE_OPTIMIZATION_SHIP` and `UE_ENABLE_OPTIMIZATION_SHIP` when the function must stay unoptimized in every build

## [03]-[RUNS]

Headless runs use the `-Cmd` binary for the build configuration, `UnrealEditor-Cmd` for Development:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Mac-DebugGame-Cmd" "<uproject>" <arguments> -unattended -nullrhi -nosplash -stdout -abslog="<file.log>"
```

- `-abslog` takes a name ending `.log` or `.txt` alone, and editors log to `~/Library/Logs/Unreal Engine/<project>Editor/<project>.log` without it
- Omit `-nullrhi` when reproducing a rendering defect

`<arguments>` selects the run:

| [INDEX] | [ARGUMENTS]                                   | [RUN]               |
| :-----: | :-------------------------------------------- | :------------------ |
|  [01]   | `-run=<commandlet>`                           | Commandlet          |
|  [02]   | `-ExecCmds="Automation RunTests <test>;Quit"` | Automation test     |
|  [03]   | None                                          | Editor for attaches |

- Unless `UseCommandletResultAsExitCode` is set, logged errors change a zero commandlet result to 1
- `-ReportExportPath="<dir>"` exports structured automation results to `index.json`
- Exit status alone names neither the tests selected nor the tests run
- `Test Completed. Result={<result>} Name={<name>} Path={<test>}` names each completed test, and `No automation tests matched` an empty filter
- `-ExecCmds` separates top-level console commands at commas. The automation parser handles `;Quit` after `Automation RunTests`
- Shut down a Python-driven editor with `unreal.SystemLibrary.quit_editor()`
- Remote execution, editor MCP tools, and console commands need the game thread, so a synchronous Python command or debugger stop can hold other work
- Calls that reach a debugger stop run from a background task, as the stop holds them until you resume

## [04]-[NATIVE]

Attach by PID to preserve a running editor. If launching under LLDB stops in unrelated Python initialization, start normally and attach after initialization. For startup code, launch with `-WaitForDebuggerNoBreak`.

1. Start the editor in a background shell with `echo $$; exec <editor command>`, which prints the PID the editor keeps
2. `session` attaches with breakpoints, which bind at once in loaded modules and in others as they load:

    ```json
    {
        "action": "attach",
        "language": "cpp",
        "pid": 12345,
        "breakpoints": [{ "function": "<Class>::<Method>" }],
        "settings": {
            "initCommands": [
                "command script import \"<engine>/Extras/LLDBDataFormatters/UEDataFormatters_2ByteChars.py\""
            ]
        }
    }
    ```

3. Trigger the code under test or let startup code run once the attach ends the engine's wait
4. Use `resume` with `action: "wait"` to read the next stop

- `-WaitForDebugger` stops at an `EXC_BREAKPOINT` in `GuardedMain` after attaching

For the editor UI, use the executable in the matching bundle, such as `<engine>/Binaries/Mac/UnrealEditor-Mac-DebugGame.app/Contents/MacOS/UnrealEditor-Mac-DebugGame`.

If macOS denies the attach, inspect the signing on the exact executable. Launcher `.app` editors can carry `com.apple.security.get-task-allow` while their ad hoc signed `-Cmd` counterparts run without the hardened runtime.

Read the failed expression and caller before resuming from a `check` or `ensure`. Under LLDB, resuming past a failed `check` can hide it from the log and exit status. An `ensure` normally logs its failure and continues.

`UEDataFormatters_2ByteChars.py` formats engine types, as `TCHAR` is `char16_t` on a Mac. If its `FName` summary recurses to Python's limit without engine symbols, run `type summary delete -w UEDataFormatters FName$`.

Read Unreal values through LLDB:
- `FName` → `expression -- <name>.ToString()` prints its text and suffix as an `FString`
- `FName` `Number` fields hold one above the printed suffix, so code names `Slot_<n>` as `FName(TEXT("Slot"), NAME_EXTERNAL_TO_INTERNAL(<n>))`
- `TMap` or `TSet` element → `frame variable -L <container>[<i>].<member>` prints an address, read by `expression -- ((<Type>*)<address>)-><call>`
- `UObject` → `expression -- <object>->GetPathName(nullptr)` supplies the default argument explicitly
- Formatted `TArray` → `frame variable <array>` lists element labels after `AllocatorInstance`, `ArrayNum`, and `ArrayMax`
- With the default allocator, read a `TArray` element with `expression -- ((<Element>*)<array>.AllocatorInstance.Data)[<i>]`

## [05]-[PYTHON]

Embedded Python starts isolated by default. Add paths through `UE_PYTHONPATH` or the Python settings' `AdditionalPaths`, as CPython ignores `PYTHONPATH` in this mode.

Enable the Python Editor Script Plugin. Use `-ExecutePythonScript="<script.py>"` when the script needs the editor and its startup level, or `-run=pythonscript -script="<script.py>"` for commandlet work. The full editor exits after the script runs unless it calls `unreal.EditorPythonScriptingLibrary.set_keep_python_script_alive(True)`.

Enable remote execution in `Config/DefaultEngine.ini` or through the editor command line:

```text
"-ini:Engine:[/Script/PythonScriptPlugin.PythonScriptPluginSettings]:bRemoteExecution=True"
```

Clients find editors by UDP multicast on `239.0.0.1:6766`, and a chosen editor connects back to the client's TCP `127.0.0.1:6776`. If loopback binding prevents discovery on macOS, set the editor's `RemoteExecutionMulticastBindAddress` and the client's `RemoteExecutionConfig.multicast_bind_address` to `0.0.0.0` and pass that config to `RemoteExecution`. Keep the default TTL of 0 for local discovery.

After the log prints `LogInit: Display: Engine is initialized`, select an editor by its project folder:

```python
import sys
from pathlib import Path
from time import monotonic, sleep

sys.path.insert(0, "<engine>/Plugins/Experimental/PythonScriptPlugin/Content/Python")
from remote_execution import RemoteExecution

client = RemoteExecution()
project = Path("<absolute project folder>").resolve()
try:
    client.start()
    deadline = monotonic() + 10
    while True:
        matches = [
            node["node_id"]
            for node in client.remote_nodes
            if (root := node.get("project_root")) and Path(root).resolve() == project
        ]
        if matches or monotonic() >= deadline:
            break
        sleep(0.1)
    if len(matches) != 1:
        raise RuntimeError(f"Expected one editor for {project}, found {len(matches)}")
    (node_id,) = matches
    client.open_command_connection(node_id)
    print(client.run_command("<code or script path>", raise_on_failure=True))
finally:
    client.stop()
```

- `run_command` waits for completion and returns `success`, `command`, `result`, and an `output` list with `type` and `output` fields per entry
- Use `unreal.SystemLibrary.execute_console_command(None, "<command>")` to run a console command. Read its output in the editor log

Unreal Editor adds `~/Documents/UnrealEngine/Python` to its search path on launch. Forge installs debugpy there on the Mac. On an unmanaged Mac, install it with the editor's Python interpreter:

```bash
uv pip install --target "$HOME/Documents/UnrealEngine/Python" --python "<engine>/Binaries/ThirdParty/Python3/Mac/bin/python3" debugpy
```

Open the listener from the editor:

```python
import debugpy
import unreal

debugpy.configure(python=unreal.get_interpreter_executable_path(), subProcess=False)
debugpy.listen(("127.0.0.1", 5678))
```

In a running editor, open the listener through remote execution, attach to `127.0.0.1:5678` with breakpoints in the target file, then run that file by absolute path. For a startup reproduction, append this to the listener script and launch it with `-ExecutePythonScript`:

```python
import runpy

debugpy.wait_for_client()
runpy.run_path("<absolute script path>", run_name="__main__")
```

- `debugpy_unreal.start()` waits for the client on its calling thread
- `debugpy_unreal.install_debugpy()` installs into the engine's Python directories
- Frozen-module notices from debugpy can appear as `LogPython: Error` and change a commandlet's exit status

## [06]-[HOT_RELOAD]

For a function-body change on macOS, run `Module Recompile <module>` in the editor console. Hot Reload loads a dylib with a numeric suffix. `Reloading module <module> after successful compile` and `Reload/Re-instancing Complete` in the log mark a finished reload.

- `Module Recompile` passes `-FailIfGeneratedCodeChanges` to UnrealHeaderTool
- Rebuild and restart after changes to reflected declarations or object layout
- Restart after rebuilding automation tests. `Failed to register test ... already registered` means the previous registration survived the reload
- Shell builds can trigger Hot Reload in the matching `.app` unless they pass `-NoHotReload`

Shell builds can relink the original module while a `-Cmd` editor keeps the old image loaded. Recompile in that editor or restart it.

## [07]-[RUN_ARTIFACTS]

Installed editor runs can leave these files under `~/Library/Application Support/Epic/`:

| [INDEX] | [PATH]                                                                 | [CONTENTS]                       |
| :-----: | :--------------------------------------------------------------------- | :------------------------------- |
|  [01]   | `UnrealEngine/Editor/ProjectEditorRecords.json`                        | Entry per project                |
|  [02]   | `UnrealEngine/<major.minor>/Saved/Config/MacEditor/EditorSettings.ini` | `RecentlyOpenedProjectFiles` row |
|  [03]   | `UnrealBuildTool/`                                                     | Build logs and `Trace.uba`       |
|  [04]   | `<path>_Intermediate_AssetRegistryCacheLock`                           | Lock file per project            |
|  [05]   | `UnrealEngine/Common/Zen/Data`                                         | Shared derived data cache        |

Editor startup can leave `AutoSDKInfo.txt` in the project log directory and `/private/tmp/Zen_<pid>_Startup`. UBT rotates its previous `Trace.uba` to a backup.
