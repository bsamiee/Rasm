# [BLUEPRINT]

Covers Blueprint script an editor runs as Kismet bytecode on the game thread, where a stop names an asset, graph, and node in place of a C++ line.

## [01]-[SITES]

Breakpoints bind only where the Blueprint compiler wrote debug sites:
- Compilers write `EX_Tracepoint` and `EX_WireTracepoint` around nodes only while `GIsEditor` holds and no commandlet runs
- Run Blueprint breakpoint reproductions in an editor, including `-Cmd` editors, rather than in commandlets (`-run=`) or `-game`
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
- `CompileAllBlueprints` returns a count of fatal issues and failed loads. Read its `Compiling Completed with` summary as exit status values truncate
- `DataValidation` returns 2 if validation could not run. Read validation results, as its default result handler returns true for invalid assets too
- `BlueprintTools.compile_blueprint(<blueprint>, <warnings_as_errors>)` of `editor_toolset.toolsets.blueprint` compiles one asset in a running editor
