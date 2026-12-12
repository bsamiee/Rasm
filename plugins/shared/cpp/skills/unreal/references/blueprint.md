# [BLUEPRINT]

## [01]-[SITES]

Recompile the asset in the editor if a breakpoint has no debug site. Kismet emits `EX_Tracepoint` and `EX_WireTracepoint` when compiling with debug data. Commandlets compile without it.

Set the breakpoint on a node, select the running instance in the Blueprint editor's Debug Object menu, and reproduce in Play In Editor. A hit enters Slate debugging mode and holds the game thread until you resume. Blueprint editor breakpoints persist per asset in `PerBlueprintSettings` of `EditorPerProjectUserSettings.ini`.

## [02]-[NATIVE_STOPS]

Attach LLDB to an editor or a `-Cmd` run with a function breakpoint suited to the failure:
- `FFrame::KismetExecutionMessage` catches script warnings and errors at their logging call
- `FBlueprintCoreDelegates::ThrowScriptException` catches Blueprint exceptions and debug sites

`ThrowScriptException` can run on worker threads. It broadcasts `OnScriptException` only on the game thread.

At the stop, run `expression -- (void)PrintScriptCallstack()` and read `Script Stack (<n> frames)` in the editor log file. Zero frames means the stopped thread has no recorded script stack. Use `-SCRIPTSTACKONWARNINGS` to include script stacks in the log or `-FATALSCRIPTWARNINGS` to make script warnings and errors fatal in a non-Shipping build.

## [03]-[CHECKS]

- `-run=CompileAllBlueprints` returns fatal issues plus failed loads. Read `Compiling Completed with` for the counts before exit status truncation
- `-run=DataValidation` returns 2 if validation fails to run. Read its results for invalid assets, even if the handler returns success

Use `unreal.BlueprintEditorLibrary.compile_blueprint(blueprint)` to compile an asset in the editor. Use `BlueprintTools.compile_blueprint(blueprint, warnings_as_errors=True)` in `editor_toolset.toolsets.blueprint` to fail on warnings and collect node diagnostics.
