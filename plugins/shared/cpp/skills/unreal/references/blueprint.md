# [BLUEPRINT]

Covers Blueprint script an editor runs as Kismet bytecode on the game thread, where a stop names an asset, graph, and node in place of a C++ line.

## [01]-[SITES]

Breakpoints bind only where the Blueprint compiler wrote debug sites:
- Compilers write `EX_Tracepoint` and `EX_WireTracepoint` around nodes only while `GIsEditor` holds and no commandlet runs
- Commandlets (`-run=`) and `-game` raise no Blueprint stop and no error, so a Blueprint question runs in an editor, `-Cmd` ones included
- Sites and runtime errors call `FBlueprintCoreDelegates::ThrowScriptException`, which broadcasts `OnScriptException` on the game thread alone
- Breakpoints set in the Blueprint editor persist per asset in `PerBlueprintSettings` of `EditorPerProjectUserSettings.ini`
- Hits of those breakpoints hold the game thread in a loop ticking Slate alone, so remote execution and MCP answer nothing until a resume

## [02]-[NATIVE_STOPS]

`cpp` sessions on an editor stop on script errors with no Blueprint breakpoint:
1. Attach by `SKILL.md` with one `function` breakpoint, which binds by name with no engine symbols:
    - `FFrame::KismetExecutionMessage` -> script errors and warnings, with the native caller in frame 1
    - `FBlueprintCoreDelegates::ThrowScriptException` -> every site and runtime error, worker threads included
2. Reproduce in Play In Editor or in an automation test of the editor
3. At a stop, repl `expression -- (void)PrintScriptCallstack()` logs `Script Stack (<n> frames)`, as Core exports the function by its C name
4. Read stack lines in the `-abslog` file while stopped. Use `GetLogEntries` of `references/model-context-protocol.md` after resuming
    - `Script Stack (0 frames)` -> stopped thread runs no script, so continue to the next hit

Reproductions take these flags:
- `-SCRIPTSTACKONWARNINGS` prints the script stack with each script warning
- `-FATALSCRIPTWARNINGS` makes script warnings and errors fatal in builds other than Shipping, for a run under the debugger alone

## [03]-[CHECKS]

Compile and asset checks are commandlet runs of `SKILL.md`, `-run=CompileAllBlueprints` and `-run=DataValidation`:
- `CompileAllBlueprints` exits with a count of fatal issues and failed loads, which wraps to 0 at 256, so its `Compiling Completed with` line decides
- `DataValidation` exits 2 when validation could not run and 1 for invalid assets through logged errors, so its `Error` lines decide
- `BlueprintTools.compile_blueprint(<blueprint>, <warnings_as_errors>)` of `editor_toolset.toolsets.blueprint` compiles one asset in a running editor
