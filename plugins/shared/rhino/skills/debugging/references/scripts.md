# [RHINO_SCRIPTS]

Covers scripts RhinoCode runs and Grasshopper 2 script components, under DNCDbg for C# and debugpy for Python 3.

## [01]-[CSHARP]

RhinoCode compiles each C# script run into a module DNCDbg reads:
- Run builds emit an embedded PDB at `OptimizationLevel.Debug` and load into a collectible context without opening the editor
- PDB documents use `file:///<path>` for a file and `file:///Users/<user>/.rhinocode/stage/<name>` for `run_csharp` text
- Component PDB documents use `rhinocode:///grasshopper/2/<component id>/<title>`
- Frames of a script file name its path at wrapper lines, component frames name no file, and locals and evaluations of both read as any C# frame
- Top-level lines compile into method `__RhinoCodeScript__.__RunScript__`, shifted by the lines its wrapper adds
- Line breakpoints by a script's path bind a wrapper line, and their stop refuses `next` and `continue` with `0x8013132d` until `session` `detach`
- Read values after the stop, as script breakpoint conditions can crash DNCDbg in `EvalMetadataHelpers::FindType` and leave Rhino suspended
- RhinoCode catches every exception a script throws, so filter `all` stops at the throw

Script breakpoints take `function` alone, bound again in the module each run loads:
- `__RhinoCodeScript__.__RunScript__` stops at the script's first top-level line
- `<Type.Method>` stops in a method of a type the script declares

Sessions run in order:
1. `session` attaches as a compiled plug-in session does, with `function` `<Type.Method>`
2. Match the target PID to its ID in `rhinocode list`, then run `rhinocode -r <id> script "<script>"`
3. `resume` `wait` answers the stop, read and stepped as any C# stop
4. Remove `__RhinoCodeScript__.__RunScript__` before the next `run_csharp` call, as its text compiles to the same method name

Use the scheduled form when triggering through `run_csharp`:

```csharp
System.Threading.Tasks.Task.Delay(500).ContinueWith(_ => Rhino.RhinoApp.InvokeOnUiThread((Action)(() => Rhino.RhinoApp.RunScript("-_ScriptEditor _Run \"<script>\"", false))));
```

## [02]-[PYTHON]

Rhino runs Python 3 on an embedded CPython 3.13 whose environment, `sys.prefix`, is `~/.rhinocode/py313-rh9`, holding no debugpy:
- `PYTHONPATH` in Rhino's launch environment reaches `sys.path`, so a folder holding debugpy for CPython 3.13 on arm64 imports
- `uv pip install --target <folder> --python-version 3.13 --python-platform aarch64-apple-darwin debugpy` fills that folder
- `sys.executable` is `Rhinoceros`, so `debugpy.listen` without `debugpy.configure(python=...)` starts another Rhino in place of its adapter
- RhinoCode runs a script under its URI, so a breakpoint by its path reads `bound` and never stops, and a `function` stop's frames name no file
- Scripts `runpy` runs carry their real path, so their line breakpoints stop and their frames show source
- `#! python3` on line 1 marks a script as Python 3, and `.py` files resolve once Python 3 started in that Rhino
- Script output reaches Rhino's command window alone, never `read` `output`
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
2. Run `-_ScriptEditor _Run "<endpoint.py>"` with `run_command`
    - `lsof -nP -iTCP:<port> -sTCP:LISTEN` lists the debugger adapter's listener
    - `No module named 'debugpy'` in the command output -> `PYTHONPATH` missed Rhino's launch, quit and launch again
    - Another Rhino opens -> `configure` line missing from `<endpoint.py>`
3. `session` `attach` with language `python`, `address` `127.0.0.1:<port>`, and breakpoints in `<script.py>` answers `state: running`
4. Trigger in the scheduled form of `[01]` with `<driver.py>` as `<script>`, then `resume` `wait`

## [03]-[GRASSHOPPER]

Script components run their Run build under the same engines:
- With a main window, a component's Debug build runs only while its script editor shows, a gate DNCDbg and debugpy never meet
- C# components take `function` `<Type.Method>` on a method their script declares
- Python components take `function` on a function their script defines, as their frames carry the component's URI
- `Script > Expire` clears cached compiler results and solves again after a fix
