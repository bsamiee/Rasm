# [RHINO_SCRIPTS]

Covers scripts RhinoCode runs and Grasshopper 2 script components, under DNCDbg for C# and debugpy for Python 3. `rhinocode` starts each script, returning before Rhino's main thread runs it, so a stop leaves the trigger free:

```bash
"/Applications/Rhino 9.app/Contents/Resources/bin/rhinocode" -r rhinocode_remotepipe_<pid> script "<script>"
```

## [01]-[CSHARP]

RhinoCode compiles each C# script run into a module DNCDbg reads:
- Run builds emit an embedded PDB at `OptimizationLevel.Debug` and load into a collectible context without opening the editor
- PDB documents use `file:///<path>` for a file and `file:///Users/<user>/.rhinocode/stage/<name>` for `run_csharp` text
- Component PDB documents use `rhinocode:///grasshopper/2/<component id>/<title>`
- Frames of a script file name its path at wrapper lines, component frames name no file, and locals and evaluations of both read as any C# frame
- Line breakpoints by a script's path bind a wrapper line, and their stop refuses `next` and `continue` with `0x8013132d` until `session` `detach`
- Read values after the stop, as script breakpoint conditions can crash DNCDbg in `EvalMetadataHelpers::FindType` and leave Rhino suspended
- RhinoCode catches every exception a script throws, so filter `all` stops at the throw

Script breakpoints take `function`, bound again in the module each run loads:
- `__RhinoCodeScript__.__RunScript__` stops at the script's first top-level line
- `<Type.Method>` stops in a method of a type the script declares

Sessions run in order:
1. `session` attaches as a compiled plug-in session does, with `function` `<Type.Method>`
2. `rhinocode` runs `<script>`
3. `resume` `wait` answers the stop, read and stepped as any C# stop
4. Remove `__RhinoCodeScript__.__RunScript__` before the next `run_csharp` call, as its text compiles to the same method name

## [02]-[PYTHON]

Rhino runs Python 3 on an embedded CPython 3.13 with `~/.rhinocode/py313-rh9` as `sys.prefix`, and `<folder>` supplies debugpy:
- `uv pip install --target <folder> --python-version 3.13 --python-platform aarch64-apple-darwin debugpy` fills `<folder>`
- `sys.executable` is `Rhinoceros`, so `debugpy.configure(python=...)` names the interpreter its adapter runs on
- RhinoCode runs a script under its URI, so a breakpoint by its path reads `bound` and never stops, and a `function` stop's frames name no file
- Scripts `runpy` runs keep their real path, so their line breakpoints stop and their frames show source
- `#! python3` on line 1 marks a script as Python 3
- Script output reaches Rhino's command window, read through `CommandHistoryWindowText`
- Stops hold the GIL, so other Python in Rhino waits until a `resume` runs on

Endpoint file `<endpoint.py>`, opening `<port>` once per Rhino process:

```python
#! python3
import sys

sys.path.insert(0, "<folder>")

import debugpy

debugpy.configure(python=f"{sys.prefix}/python3.13", subProcess=False)
debugpy.listen(<port>)
```

Driver file `<driver.py>`, running the script under its real path:

```python
#! python3
import runpy

runpy.run_path("<script.py>", run_name="__main__")
```

Sessions run in order:
1. `rhinocode` runs `<endpoint.py>`, and `lsof -nP -iTCP:<port> -sTCP:LISTEN` lists the adapter's listener
2. `session` `attach` with language `python`, `address` `127.0.0.1:<port>`, and breakpoints in `<script.py>` answers `state: running`
3. `rhinocode` runs `<driver.py>`, then `resume` `wait` answers the stop

## [03]-[GRASSHOPPER_2]

Script components run their Run build under the same engines:
- DNCDbg and debugpy stop in the Run build, as a component's Debug build runs only while its script editor shows
- C# components take `function` `<Type.Method>` on a method their script declares
- Python components take `function` on a function their script defines, as their frames hold the component's URI
- `Script > Expire` clears cached compiler results and solves again after a fix
