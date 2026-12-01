# [BLUEPRINT]

Covers Blueprint script an editor runs as Kismet bytecode on the game thread, where a stop is named by asset path, graph, node GUID, and the play-in-editor (PIE) object in place of a C++ line.

## [01]-[SITES]

Breakpoints bind only where the Blueprint compiler wrote debug sites:
- Compilers write `EX_Tracepoint` before each impure node and `EX_WireTracepoint` after it where debug data exists, which an editor holds and a commandlet lacks
- Commandlets (`-run=`) bind no Blueprint breakpoint and `-game` raises none, with no error, so a Blueprint question runs in an editor
- `UnrealEditor-Cmd <uproject> -ExecCmds="<commands>" -nullrhi -unattended` is an editor and no commandlet, so its Blueprints hold sites
- VM broadcasts `FBlueprintCoreDelegates::OnScriptException` at `EX_Breakpoint`, `EX_Tracepoint`, `EX_WireTracepoint`, and each runtime error
- Script on a worker thread (thread-safe animation functions) raises no event, and pure nodes and uncompiled graphs hold no site

## [02]-[NATIVE_STOPS]

`cpp` sessions on an editor stop on script errors with no Blueprint breakpoint:
1. Attach by the native route of `SKILL.md`, with `functions` `[{"name": "FFrame::KismetExecutionMessage"}]` for script errors and warnings, or `FBlueprintCoreDelegates::ThrowScriptException` for every script event, which bind by name with no symbols package
2. Reproduce in PIE or in a test run of the editor
3. At the stop, `evaluate` `{"expression": "expression -- (void)PrintScriptCallstack()", "context": "repl"}` writes the script stack to the log, as `UnrealEditor-Core` exports the function `extern "C"`
4. `GetLogEntries` over `unreal-mcp` or the log file reads the stack
    - No script frame in the log -> the stopped thread runs no script, continue to the next hit

Reproductions take these flags:
- `-SCRIPTSTACKONWARNINGS` prints the script stack with each script warning
- `-FATALSCRIPTWARNINGS` makes script warnings and errors fatal in non-shipping builds, for a run under the debugger alone
- Neither flag makes a node breakpoint

## [03]-[EDITOR_DEBUGGER]

Blueprint debugger of the editor serves a person at the editor, and every stop and resume pulls focus to the editor:
- Breakpoints and watches set in the Blueprint editor (F9) or under Tools, Blueprint Debugger persist in `[/Script/BlueprintGraph.BlueprintEditorSettings]` of `EditorPerProjectUserSettings.ini`
- Hits set `GIntraFrameDebuggingGameThread`, bring the Blueprint editor to the node, run a nested Slate loop, and focus the PIE viewport on resume
- Its loop refuses to start under a modal window or a tick of the main editor window
- While it holds a stop, `UObject::ProcessEvent` returns at once, Python remote execution waits, and `unreal-mcp` answers nothing, as its HTTP server ticks on the core ticker
- `FKismetDebugUtilities` answers `GetCurrentInstruction` and `GetMostRecentBreakpointHit` during that stop alone, and its `RequestSingleStepIn`, `RequestStepOver`, and `RequestStepOut` have no Python, console, or MCP binding

## [04]-[CHECKS]

Compile and asset checks run headless:

```bash
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" -run=CompileAllBlueprints -unattended -nullrhi -nosplash -stdout
"<engine>/Binaries/Mac/UnrealEditor-Cmd" "<uproject>" -run=DataValidation -unattended -nullrhi -nosplash -stdout
```

- `CompileAllBlueprints` exits with its count of fatal issues plus failed loads, which wraps to 0 at a multiple of 256, so its `Compiling Completed with` summary line decides
- `DataValidation` exits 2 only when validation could not run, and invalid assets reach exit 1 through logged errors alone, so its `Error` lines decide
- `BlueprintTools.compile_blueprint(<blueprint>, <warnings_as_errors>)` of `editor_toolset.toolsets.blueprint` compiles one asset in a running editor, and `get_pin_value` reads graph defaults, never live values
