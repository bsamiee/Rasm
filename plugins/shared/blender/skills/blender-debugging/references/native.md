# [NATIVE]

Reads of faults in Blender's own code: evaluation, native frames, and GPU work.

## [01]-[EVALUATION]

Dependency graph reads run through `execute_blender_code` or a background script:

```python
import bpy

graph = bpy.context.evaluated_depsgraph_get()
result = {"stats": graph.debug_stats(), "relations": graph.debug_relations_graphviz()}
```

- `debug_relations_graphviz` answers DOT text, which `dot -Tsvg` draws
- `--debug-depsgraph-tag`, `--debug-depsgraph-eval`, and `--debug-depsgraph-time` print tags, evaluation order, and cost
- `bpy.app.debug_depsgraph` and its `debug_depsgraph_*` siblings switch the same output in a running Blender
- `--debug-depsgraph-no-threads` evaluates on one thread, and a fault gone under it is a race the flag does not fix

Drivers read `driver.is_valid` and `driver.is_simple_expression` first:
- Simple expressions evaluate in C++ with no Python frame, so the value is read on the evaluated object after each `scene.frame_set`
- Other expressions run Python in a trusted file alone, `--enable-autoexec` trusting a file a background run loads

## [02]-[NATIVE_FRAMES]

Installed Blender carries the hardened runtime with no `get-task-allow` (`codesign -d --entitlements - <app>`), which refuses LLDB launch and attach with `Not allowed to attach to process`. Native frames come from a copy signed ad hoc:
1. `cp -Rc <app> <run>/Blender.app` and `codesign --force --sign - <run>/Blender.app`
2. `session` launches `<run>/Blender.app/Contents/MacOS/Blender` with `language` `cpp`, the program's arguments, and `--disable-crash-handler`
3. `function` `<namespace>::<function>` stops on entry, and the answer lists frames without a file
4. `repl` `bt` prints each frame's function
5. After detaching, make the copy's directories writable with `find <run>/Blender.app -type d -exec chmod u+w {} +`, then delete the copy

- Re-sign the copy alone, as privacy grants and updates key on an installed app's signature
- Releases include no dSYM, so frames hold names alone, and lines and locals need a build of the commit `blender --version` prints
- `command script import <file>` loads Blender's formatter, `tools/debug/lldb/blender_lldb_formatter.py` at the running commit
- `--debug-exit-on-error` ends the process at the first internal error, `--debug-memory` guards every allocation

## [03]-[GPU]

GPU faults take the switch of their kind:
- Metal API and shader validation take the launch variables `cpp:metal` states, each reporting defects the other misses
- `--debug-gpu-shader-source <name>` writes one shader's source into `Shaders/` of the working folder
- `--profile-gpu` writes `profile.json`, a Trace Event Format file of GPU debug groups, into the working folder
- Viewport draws are timed by `bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=<n>)`, as `bpy` and `gpu` have no GPU timer query

Install `pyobjc-framework-Metal` into `<scripts>/modules` for Blender's Python minor and macOS architecture. Launch Blender with `BLENDER_SYSTEM_SCRIPTS=<scripts>` and `MTL_CAPTURE_ENABLED=1`, then run the [capture template](../templates/gpu_capture.py).

1. `<absolute file>` names the `.gputrace` file
2. `with` block holds `bpy.ops.render.render()`, or `bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1)` for a viewport draw
3. `gpudebug --oneshot --json -t <file> -c list` reads it headless, `-c "go commands/cb<n>"` descending into a command buffer

- `RuntimeError` naming `MTL_CAPTURE_ENABLED=1` -> the launch lacked the variable
- Cycles GPU renders capture through the same template, compiling kernels for minutes on first use and writing gigabytes, so `samples` stays low
- `--debug-gpu-scope-capture` writes no file, and `gpucapture` lists the installed app as `[non-debuggable]`
