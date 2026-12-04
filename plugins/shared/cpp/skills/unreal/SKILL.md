---
name: unreal
description: "Use when writing code an Unreal Engine module or a package it links compiles, or debugging, rebuilding, or reloading C++, Python, or Blueprint running inside Unreal Engine on macOS, or reading its logs, crash reports, and traces, covering module build rules, editor attaches, native stops, automation tests, Hot Reload, embedded Python, Blueprint stops, and Unreal Insights"
---

# [CPP_UNREAL]

Covers code an Unreal Editor, commandlet, or automation run executes on a Mac, and the C++ its modules compile. Use `tool:debugging` for method and sessions, `cpp:debugging` for C++ values and stops, and `python:debugging` for debugpy sessions.

[REFERENCES]:
- [01]-[BLUEPRINT](references/blueprint.md): Script stops, the Blueprint debugger, and headless compile checks
- [02]-[CRASH_REPORTING](references/crash-reporting.md): Logs, assertions, crash folders, and module symbols
- [03]-[UNREAL_INSIGHTS](references/unreal-insights.md): Trace recording and export
- [04]-[MODEL_CONTEXT_PROTOCOL](references/model-context-protocol.md): Epic's editor server, its start, and toolsets

## [01]-[ENGINE]

Facts read before any session, in order:
1. Engine: `<engine>` is the `Engine` folder of the install the project's `EngineAssociation` names, `/Users/Shared/Epic Games/UE_<major.minor>/Engine` by default
2. Release: `jq '{MajorVersion, MinorVersion, PatchVersion, Changelist}' "<engine>/Build/Build.version"`, as engine behavior changes by release
3. Configuration: Development compiles project modules `-O3`, DebugGame `-O0`, so a value read takes DebugGame:

    ```bash
    "<engine>/Build/BatchFiles/RunUBT.sh" -TargetType=Editor Mac DebugGame -Project=<uproject> -WaitMutex -architecture=arm64
    ```

    - One module unoptimized -> `<ModuleConfiguration><DisableOptimizeCode><Item><module></Item>` in `BuildConfiguration.xml`
    - One function unoptimized -> `UE_DISABLE_OPTIMIZATION` before it and `UE_ENABLE_OPTIMIZATION` after it
    - Packaged plug-in -> AutomationTool `BuildPlugin` builds its editor modules in Development alone

4. Symbols: engine frames name functions and read no locals until the Launcher option Editor symbols for debugging installs them

Engine frames without those symbols answer `debug map object file "/Users/build/..." containing debug info does not exist`. Launcher engines sign `UnrealEditor.app` and `UnrealEditor-Mac-DebugGame.app` ad hoc with `com.apple.security.get-task-allow`, and their `-Cmd` binaries ad hoc without a hardened runtime, so each takes an attach. Project modules record absolute source paths, as UnrealBuildTool passes no prefix map on a Mac, and line breakpoints bind by them.

## [02]-[ROUTES]

| [INDEX] | [QUESTION]                                   | [ROUTE]                                      |
| :-----: | :------------------------------------------- | :------------------------------------------- |
|  [01]   | Wrong value or path in a C++ module          | `[03]` on a DebugGame build                  |
|  [02]   | `check`, `ensure`, fatal log, or crash       | `references/crash-reporting.md`, then `[03]` |
|  [03]   | Failing automation test                      | `[03]` over a test run                       |
|  [04]   | Python running in the editor                 | `[04]`, native code under it by `[03]`       |
|  [05]   | Blueprint runtime error or wrong script path | `references/blueprint.md`                    |
|  [06]   | Hitch, slow frame, memory growth             | `references/unreal-insights.md`              |
|  [07]   | Rebuilt module behaves as before             | `[05]`                                       |

## [03]-[NATIVE]

Engine processes take an attach, as one launched by LLDB stops at an `ensure` inside `FPythonScriptPlugin::InitializePython`:
1. Start the process in a background task whose shell prints its PID and becomes the engine:

    ```bash
    echo $$; exec "<engine>/Binaries/Mac/UnrealEditor-Mac-DebugGame-Cmd" "<uproject>" <arguments> -unattended -nullrhi -nosplash -stdout -abslog=<file.log> -WaitForDebuggerNoBreak
    ```

    - Commandlet -> `<arguments>` is `-run=<commandlet>`
    - Automation test -> `<arguments>` is `-ExecCmds="Automation RunTests <test>;Quit"`, and `Test Completed. Result={<result>}` lines report each test
    - Editor with a window -> `<engine>/Binaries/Mac/UnrealEditor-Mac-DebugGame.app/Contents/MacOS/UnrealEditor-Mac-DebugGame`
    - `-WaitForDebugger` in place of `-WaitForDebuggerNoBreak` -> an `EXC_BREAKPOINT` stop in `GuardedMain` once attached, which `continue` passes

2. `session` attaches with its breakpoints, which bind before the engine leaves its wait or as their module loads:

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

3. `resume` `{"action": "wait", "wait_seconds": 300}`, as an engine start outlasts the default wait

`UEDataFormatters_2ByteChars.py` formats `FString`, `TArray`, `TMap`, and `TSet`, as `TCHAR` is `char16_t` on a Mac. Its `FName` summary recurses to Python's limit on every name without engine symbols, so the session deletes it.

Failed checks and ensures stop an attached session with no breakpoint, and a check's values are read before any resume. Readings at a stop:
- `EXC_BREAKPOINT` on a `check` or `checkf` line -> failed check, and `continue` runs on as if it held, with no log line and a normal exit
- `EXC_BREAKPOINT` in a lambda frame on an `ensure` line -> failed ensure, and `continue` logs `Ensure condition failed` and runs on
- `FName` value -> repl `expression -- <name>.ToString()` prints its text, number included (`Invoice_6`)
- `UObject` identity -> repl `expression -- <object>->GetPathName(nullptr)`
- `frame variable <array>[<i>].<member>` refused -> `frame variable ((<Element>*)<array>.AllocatorInstance.Data)[<i>].<member>`

Stopped game threads hold the Model Context Protocol server, Python remote execution, and Hot Reload until `resume`, as each ticks on the game thread. Evaluations run engine code on the stopped thread, so they call reads (`ToString`, `GetPathName`) and no function that changes objects.

## [04]-[PYTHON]

Editors embed CPython in an isolated interpreter (`sys.flags.isolated` is 1), `<section>` standing for `/Script/PythonScriptPlugin.PythonScriptPluginSettings`: `PYTHONPATH` is ignored, `UE_PYTHONPATH` and `AdditionalPaths` of `[<section>]` are read, and `debugpy` is not bundled.

Remote execution runs Python and console commands in a running editor:
- Clients find editors by UDP multicast on `239.0.0.1:6766`, and the chosen editor connects back to the client's TCP `127.0.0.1:6776`
- Editors answer under `bRemoteExecution=True` and `RemoteExecutionMulticastBindAddress=0.0.0.0` of `[<section>]`, in `Config/DefaultEngine.ini` or on the command line: `"-ini:Engine:[<section>]:bRemoteExecution=True,[<section>]:RemoteExecutionMulticastBindAddress=0.0.0.0"`
- Clients bind `0.0.0.0` too, as a Mac delivers no multicast datagram to a socket bound to `127.0.0.1`, the default
- Commandlets answer only while their code ticks `FTSTicker::GetCoreTicker()`, as the engine loop never runs
- Code `unreal.SystemLibrary.execute_console_command(None, "<command>")` runs a console command

Clients take the engine's module, choose the editor by its project folder with a trailing slash, and run code or a script path:

```python
import sys
import time

sys.path.insert(0, "<engine>/Plugins/Experimental/PythonScriptPlugin/Content/Python")
import remote_execution

config = remote_execution.RemoteExecutionConfig()
config.multicast_bind_address = "0.0.0.0"
client = remote_execution.RemoteExecution(config)
client.start()
deadline = time.monotonic() + 10
while not (nodes := [node for node in client.remote_nodes if node.get("project_root") == "<project>/"]) and time.monotonic() < deadline:
    time.sleep(0.1)
client.open_command_connection(nodes[0]["node_id"])
print(client.run_command("<code or script path>"))
client.stop()
```

`run_command` answers `{'success': ..., 'command': ..., 'result': ..., 'output': [{'type': ..., 'output': ...}]}`, printed output as `Info` rows and standard error as `Error` rows.

Python stops take a debugpy listener inside the editor:
1. `uv pip install --target <dir> --python "<engine>/Binaries/ThirdParty/Python3/Mac/bin/python3" debugpy` writes `debugpy` for the editor's interpreter
2. Remote execution starts the listener, which returns at once:

    ```python
    import sys

    sys.path.insert(0, "<dir>")
    import debugpy
    import unreal

    debugpy.configure(python=unreal.get_interpreter_executable_path())
    debugpy.listen(("127.0.0.1", <port>))
    ```

3. `session` `{"action": "attach", "language": "python", "address": "127.0.0.1:<port>", "settings": {"redirectOutput": true}, "breakpoints": [...]}`
4. Remote execution from a background task runs the script by path, as a stop holds the call until `resume`

- `debugpy_unreal.start()` calls `wait_for_client()` on the calling thread and blocks the editor, and `install_debugpy()` runs `pip` into the engine
- `LogPython: Error` rows of debugpy's frozen-modules notice change no breakpoint, and count as logged errors, so a commandlet exits 1

## [05]-[HOT_RELOAD]

C++ rebuilds reach a running editor through Hot Reload, as Live Coding builds for Windows alone. Edits decide the path:
- Function body of a loaded project or project plug-in module -> console `Module Recompile <module>` through remote execution builds and reloads it
- Reflected header, `UCLASS`, `USTRUCT`, layout, or native dependency -> quit, rebuild, start, attach, as `Module Recompile` refuses changed generated code

UnrealBuildTool finds a running editor through `<engine>/Intermediate/EditorRuns/<pid>`:
- Processes match by executable path: `UnrealEditor.app` for Development, `UnrealEditor-Mac-<configuration>.app` for others, so a `-Cmd` process takes no reload
- Matched builds write numbered files, `-<NNNN>` after the module name (`libUnrealEditor-<module>-0001-Mac-DebugGame.dylib`), and leave loaded ones in place
- Shell builds of a project whose editor runs write numbered files for that editor unless they pass `-NoHotReload`
- Hot Reload stays off under `-unattended` and in commandlets, and a reload a build starts during Play In Editor waits until it ends
- `read` `{"of": "modules"}` naming the numbered file, and a stop in the changed line, prove new code runs

## [06]-[MODULES]

UnrealBuildTool compiles each Mac module source with flags a package it links matches:

| [INDEX] | [FLAG]                                               | [SETTING]                                      |
| :-----: | :--------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `-std=c++20`                                         | `CppStandardVersion`, `Cpp23` experimental     |
|  [02]   | `-fno-rtti`                                          | `bUseRTTI` false                               |
|  [03]   | `-fexceptions`                                       | Every Mac module, whatever `bEnableExceptions` |
|  [04]   | `-fvisibility-ms-compat -fvisibility-inlines-hidden` | `bHideSymbolsByDefault` true                   |
|  [05]   | `-x objective-c++`, no `-fobjc-arc`                  | `bEnableObjCAutomaticReferenceCounting` false  |
|  [06]   | `-ffp-contract=off`                                  | `FPSemantics` `Default` or `Precise`           |

- Objective-C headers a package shares compile under manual reference counting in a module, so their declarations hold under both
- Floating results of a package compiled with contraction on differ from the module's, so its build takes `-ffp-contract=off`
- `<project>/Intermediate/Build/Mac/arm64/UnrealEditor/<configuration>/<module>/<source>.o.rsp` holds a source's whole command
- Mac modules use Xcode's libc++, and Linux modules the toolchain's static libc++ under `-nostdinc++`, which a package passing standard types matches
- Editors build for the host's architecture, and `BuildPlugin` builds Mac plug-ins `arm64+x64`, so a package a packaged plug-in links holds both
- `Config/Mac/Mac_SDK.json` states `EditorDeploymentTarget` and `DeploymentTarget`, and a package linking into both takes the lower
- Plug-in code takes engine containers, type prefixes, and reflection macros, and converts engine types at its calls into a package
