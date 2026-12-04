# [BLUEPRINT]

Covers Blueprint script an editor runs as Kismet bytecode on the game thread, where a stop is named by asset path, graph, node, and the Play In Editor object in place of a C++ line.

## [01]-[SITES]

Breakpoints bind only where the Blueprint compiler wrote debug sites:
- Compilers write `EX_Tracepoint` and `EX_WireTracepoint` around nodes only while `GIsEditor` holds and no commandlet runs
- Commandlets (`-run=`) and `-game` raise no Blueprint stop, with no error, so a Blueprint question runs in an editor
- `UnrealEditor-Cmd <uproject> -ExecCmds="<commands>" -nullrhi -unattended` is an editor and no commandlet, so its Blueprints hold sites
- Sites and runtime errors call `FBlueprintCoreDelegates::ThrowScriptException`, which broadcasts `OnScriptException` on the game thread alone

## [02]-[NATIVE_STOPS]

`cpp` sessions on an editor stop on script errors with no Blueprint breakpoint:
1. Attach by the native route of `SKILL.md`, with one `function` breakpoint by name, as each binds with no engine symbols:
    - `FFrame::KismetExecutionMessage` -> script errors and warnings, frame 1 the native caller
    - `FBlueprintCoreDelegates::ThrowScriptException` -> every site and error, worker threads included
2. Reproduce in Play In Editor or in a test run of the editor
3. At the stop, repl `expression -- (void)PrintScriptCallstack()` logs `Script Stack (<n> frames)`, as Core exports the function by its C name
4. `GetLogEntries` of `references/model-context-protocol.md`, or the log file, reads the stack
    - `Script Stack (0 frames)` -> the stopped thread runs no script, continue to the next hit

Reproductions take these flags:
- `-SCRIPTSTACKONWARNINGS` prints the script stack with each script warning
- `-FATALSCRIPTWARNINGS` makes script warnings and errors fatal in non-shipping builds, for a run under the debugger alone
- Neither flag makes a node breakpoint

## [03]-[EDITOR_DEBUGGER]

Blueprint debugger of the editor serves a person at the editor, and every stop brings the Blueprint editor to the node:
- Breakpoints and watches set in the Blueprint editor persist per asset in `PerBlueprintSettings` of `EditorPerProjectUserSettings.ini`
- Hits set `GIntraFrameDebuggingGameThread` and run a nested loop that ticks Slate alone until resume
- Its loop refuses to start under an open modal window or inside Slate's own tick
- `UObject::ProcessEvent` returns at once during that stop, logging `Cannot call UnrealScript ... while stopped at a breakpoint`
- Python remote execution and the Model Context Protocol server answer nothing during that stop, as both tick on the core ticker
- `FKismetDebugUtilities` answers `GetCurrentInstruction` and `GetMostRecentBreakpointHit` during that stop alone

## [04]-[CHECKS]

Compile and asset checks run headless:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" -run=CompileAllBlueprints -unattended -nullrhi -nosplash -stdout
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" -run=DataValidation -unattended -nullrhi -nosplash -stdout
```

- `CompileAllBlueprints` exits with its count of fatal issues plus failed loads, which wraps to 0 at a multiple of 256, so its `Compiling Completed with` summary line decides
- `DataValidation` exits 2 only when validation could not run, and invalid assets reach exit 1 through logged errors alone, so its `Error` lines decide
- `BlueprintTools.compile_blueprint(<blueprint>, <warnings_as_errors>)` of `editor_toolset.toolsets.blueprint` compiles one asset in a running editor
