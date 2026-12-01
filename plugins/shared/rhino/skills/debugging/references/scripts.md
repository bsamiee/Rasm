# [RHINO_SCRIPTS]

Covers scripts RhinoCode runs and Grasshopper 2 script components, under DNCDbg for C# and debugpy for Python 3.

## [01]-[CSHARP]

RhinoCode compiles each C# script run into a module DNCDbg reads:
- Run builds emit an embedded PDB at `OptimizationLevel.Debug` and load from memory into a collectible load context, so no Debug build and no open editor is needed
- Documents are `file:///<path>` for a script file, `file:///Users/<user>/.rhinocode/stage/<name>` for text `run_csharp` passes, and `rhinocode:///grasshopper/2/<component id>/<title>` for a component
- Frames of a script module read `external, no source`, while their locals and evaluations read as any C# frame
- Top-level lines compile into method `__RhinoCodeScript__.__RunScript__`, shifted by the lines its wrapper adds
- Line breakpoints by a script's path bind a wrapper line, and their stop refuses `next` and `continue` with `0x8013132d` until `session` `detach`
- Conditions on a script breakpoint crash DNCDbg in `EvalMetadataHelpers::FindType` and leave Rhino's runtime suspended, so values are read after the stop
- RhinoCode catches every exception a script throws, so `exceptions` `["all"]` stops at the throw

Script breakpoints are `functions` alone, bound again in the module each run loads:
- `__RhinoCodeScript__.__RunScript__` stops at the script's first top-level line
- `<Type.Method>` stops in a method of a type the script declares

Sessions run in order:
1. `session` attaches as a compiled plug-in session does, with `"functions":[{"name":"<Type.Method>"}]`
2. `run_csharp` schedules the run after its call returns:

```csharp
System.Threading.Tasks.Task.Delay(500).ContinueWith(_ => Rhino.RhinoApp.InvokeOnUiThread((Action)(() => Rhino.RhinoApp.RunScript("-_ScriptEditor _Run \"<script>\"", false))));
```

3. `resume` `wait` answers the stop, read and stepped as any C# stop
4. `breakpoints` `{"functions":[]}` before the next `run_csharp` call ends a `__RhinoCodeScript__.__RunScript__` breakpoint, as each call compiles its own text into it

## [02]-[PYTHON]

Rhino runs Python 3 on an embedded CPython 3.13 whose environment, `sys.prefix`, is `~/.rhinocode/py313-rh9`, holding no debugpy:
- `PYTHONPATH` in Rhino's launch environment reaches `sys.path`, so a folder holding debugpy for CPython 3.13 on arm64 imports
- `uv pip install --target <folder> --python-version 3.13 --python-platform aarch64-apple-darwin debugpy` fills that folder
- `sys.executable` is `Rhinoceros`, so `debugpy.listen` without `debugpy.configure(python=...)` starts another Rhino in place of its adapter
- RhinoCode runs a script under its URI, so a breakpoint by its path reads `bound` and never stops, and a `functions` stop reads `external, no source`
- Scripts `runpy` runs carry their real path, so their line breakpoints stop and their frames show source
- `#! python3` on line 1 marks a script as Python 3, and `.py` files resolve once Python 3 started in that Rhino
- Script output reaches Rhino's command window alone, never `read` `of: output`
- Stops hold the GIL, so other Python in Rhino waits until a `resume` runs on

Endpoint file `<endpoint.py>`, opening `<port>`:

```python
#! python3
import sys

import debugpy

debugpy.configure(python=f"{sys.prefix}/python3.13", subProcess=False)
debugpy.listen(("127.0.0.1", <port>))
```

Driver file `<driver.py>`, running the script under its real path:

```python
#! python3
import runpy

runpy.run_path("<script.py>", run_name="__main__")
```

Sessions run in order:
1. Rhino launches with `PYTHONPATH=<folder>` in its environment
2. `run_command` `-_ScriptEditor _Run "<endpoint.py>"` prints pydevd's frozen modules warning, then `lsof -nP -iTCP:<port> -sTCP:LISTEN` lists the listener
    - `No module named 'debugpy'` in the command output -> `PYTHONPATH` missed Rhino's launch, quit and launch again
    - Another Rhino opens -> `configure` line missing from `<endpoint.py>`
3. `session` `{"action":"attach","language":"python","address":"127.0.0.1:<port>","breakpoints":[{"file":"<script.py>","statement":"<line text>"}]}` answers `state: running`
4. Trigger in the scheduled form of `[01]` step 2 with `<driver.py>` as `<script>`, then `resume` `wait`

## [03]-[GRASSHOPPER]

Script components run their Run build under the same engines:
- With a main window, a component's Debug build runs only while its script editor shows, a gate DNCDbg and debugpy never meet
- C# components take `functions` `<Type.Method>` on a method their script declares
- Python components take `functions` on a function their script defines, as their frames carry the component's URI
- `Script > Expire` clears cached compiler results and solves again after a fix
