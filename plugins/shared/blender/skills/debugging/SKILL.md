---
name: debugging
description: "Use when Python or native code inside Blender gives a wrong value, raises, hangs, crashes, or never stops at a breakpoint, covering debug endpoints, stops by code kind, extension reloads, stack dumps, crash reports, native frames, and GPU captures"
---

# [BLENDER_DEBUGGING]

Covers code Blender runs on macOS, in a GUI or a background run, under the `debugger` MCP server. Use `tool:debugging` for the method, sessions, breakpoints, stops, reads, detach, and the report. Use `python:debugging` for debugpy and interpreter behavior outside a host. Use `blender:host` for launching, driving, and quitting Blender and its logs. Use `blender:extensions` for extension builds, installs, and lifecycle.

[REFERENCES]:
- [01]-[CRASH](references/crash.md): Stack dumps and crash outputs of a Blender that hangs or dies
- [02]-[NATIVE](references/native.md): Evaluation, native frames, and GPU work of Blender's own code

[TEMPLATES]:
- [01]-[DEBUG_ENDPOINT](templates/debug_endpoint.py): Startup module opening a debugpy endpoint on SIGUSR2 or a `BLENDER_DEBUGPY_PORT` launch, dumping stacks on signals
- [02]-[GPU_CAPTURE](templates/gpu_capture.py): Metal work of one call captured into a `.gputrace` file

## [01]-[ROUTES]

Each question takes one route:

| [INDEX] | [QUESTION]                                    | [ROUTE]                                  |
| :-----: | :-------------------------------------------- | :--------------------------------------- |
|  [01]   | Wrong value or raise in a running Blender     | Signal endpoint ([02]), session ([03])   |
|  [02]   | Extension import or `register()` fails        | Launch hold ([02]), session ([03])       |
|  [03]   | Script or command in a background run         | Launch hold ([02]), session ([03])       |
|  [04]   | Hang                                          | Signal endpoint ([02]), `resume` `pause` |
|  [05]   | Hang answering no pause, or a dead process    | [CRASH](references/crash.md)             |
|  [06]   | Evaluation order, driver value, native or GPU | [NATIVE](references/native.md)           |

## [02]-[ENDPOINT]

Endpoints open through the [template](templates/debug_endpoint.py), installed once per scripts folder `BLENDER_SYSTEM_SCRIPTS` names for each launch:
1. `blender --background --factory-startup --python-expr "import sys; print(sys.version_info[:2])"` prints Blender's Python minor
2. `MACOSX_DEPLOYMENT_TARGET=$(sw_vers -productVersion) uv pip install --target <scripts>/modules --python-version 3.<minor> --python-platform aarch64-apple-darwin debugpy`
3. Template copied to `<scripts>/startup/debug_endpoint.py`, which registers before extensions import

- Installs without the deployment target take debugpy's pure wheel, which attaches with `tracer: pure python`
- Every process the template armed holds `<temp>/blender-debug/<pid>.stacks`
- `<temp>` is the launching shell's `TMPDIR`, `getconf DARWIN_USER_TEMP_DIR` for a GUI the Dock opened, and `/tmp` when that folder is missing

Running Blender opens its endpoint on a signal:
1. `ps -o pid,command -p <pid>` names the process, and `ls <temp>/blender-debug/<pid>.stacks` proves the template armed it
    - `.stacks` absent -> the process started before the install or its log holds `ModuleNotFoundError: No module named 'debugpy'`
    - SIGUSR2 ends a process with no `.stacks`, as its default action terminates
2. `kill -USR2 <pid>`, then `<temp>/blender-debug/<pid>.port` holds the port within seconds, a GUI idle in its event loop included
3. Later SIGUSR2 signals change nothing, and the endpoint serves one client at a time and each later client after a detach

Startup and background code wait for a client from launch, run as a background command:

```bash
BLENDER_DEBUGPY_PORT=<port> blender --python-use-system-env --background --python-exit-code 1 --python <script.py> > <log> 2>&1
```

- `--no-window-focus` in place of `--background --python-exit-code 1` holds a GUI, which draws nothing and answers no Blender MCP call until a client attaches
- `lsof -nP -iTCP:<port> -sTCP:LISTEN` prints the listener, and no line means `<log>` holds the import error
- `BLENDER_DEBUGPY_PORT` leaves the environment at startup, so Blender processes the run starts take their own port in their own launch
- Python children Blender starts (extension installer, pip, `multiprocessing`) run outside the session
- `PYTHON*` variables reach Blender under `--python-use-system-env` alone, `PYTHON_FROZEN_MODULES=off` among them for standard library breakpoints

## [03]-[SESSION]

Sessions attach once the endpoint listens:
1. `session` with the call below, its answer reading `tracer: compiled`, then `state: running`
2. Trigger ([04]) from a one-shot timer, as a stop holds the main thread and every Blender MCP call until the program resumes
3. `resume` `wait` answers the stop with frames, the exception, and locals

```json
{"action": "attach", "language": "python", "address": "127.0.0.1:<port>",
 "breakpoints": [{"file": "<absolute source file>", "statement": "<text of the line>"}],
 "exceptions": ["raised"],
 "settings": {"pathMappings": [{"localRoot": "<source folder>", "remoteRoot": "<folder Blender loads the code from>"}],
              "rules": [{"path": "<folder Blender loads the code from>/**", "include": true}, {"path": "**", "include": false}]}}
```

Arguments and their reasons:
- `raised` with `rules` stops at a raise inside that folder alone, as Blender catches what operators, timers, handlers, and `register()` raise
- `uncaught` stops in none of those callbacks
- `rules` apply in order and the first match decides, so the include stands first
- `pathMappings` name an installed copy's source, code Blender loads from its source path taking none
- Packages bundled inside an extension take their own mapping before the extension root, as the first matching root wins
- `tracer: pure python` -> debugpy holds no compiled tracer for Blender's Python minor, install of [02] again

Trigger from `execute_blender_code`, the timer returning at once:

```python
import bpy


def trigger():
    <one call that reaches the code>


bpy.app.timers.register(trigger, first_interval=0.5)
result = {"scheduled": True}
```

- Code an MCP server sends runs through `exec` as `<string>` under the server's file, where no breakpoint stops, while the files it calls stop
- Stops inside the trigger's own code take a file `bpy.ops.script.python_file_run(filepath="<absolute file>")` runs
- Reads at a stop name members through `evaluate`, as `read` of a `Panel` value in `draw` reads every RNA member and has crashed Blender
- `evaluate` runs no `bpy.ops` call, as an operator runs on the held main thread

## [04]-[STOPS]

Each kind of code has its trigger and breakpoint:

| [INDEX] | [CODE]                         | [TRIGGER]                                        | [BREAKPOINT]                          |
| :-----: | :----------------------------- | :----------------------------------------------- | :------------------------------------ |
|  [01]   | Import, `register()`           | Launch hold, reload ([05])                       | Line, `bpy.data` restricted           |
|  [02]   | Operator `poll`, `execute`     | `bpy.ops` call, `temp_override` for an editor    | Line in the method                    |
|  [03]   | Modal operator                 | `'INVOKE_DEFAULT'` call in a GUI                 | Line with `condition` on `event.type` |
|  [04]   | Panel or menu `draw`           | `wm.redraw_timer(type="DRAW_WIN", iterations=1)` | Line with a `condition`               |
|  [05]   | Timer                          | Registration in a GUI                            | Line                                  |
|  [06]   | Load or frame handler          | File load, `scene.frame_set(<frame>)`            | Line in the callback                  |
|  [07]   | Render handler, `RenderEngine` | `bpy.ops.render.render()` in a GUI               | Line, stopping on the render thread   |
|  [08]   | Driver function                | `scene.frame_set(<frame>)`                       | Line in the function's file           |
|  [09]   | `--python <file>`              | Launch hold                                      | Line                                  |
|  [10]   | `--python-expr`                | Launch hold                                      | `{"file": "<string>", "line": <n>}`   |

- Callbacks of `draw`, `modal`, and `depsgraph_update_post` run many times a second, so their breakpoints take a `condition`
- `--debug` turns off mouse grab, so a stop inside a modal operator frees the pointer, and turns on memory checks that move timing
- `PYDEVD_USE_SYS_MONITORING=0` loses stops in threads Blender creates (render jobs, driver evaluation)

## [05]-[RELOAD]

Reloads keep the process, the session, and its breakpoints:
1. `resume` `continue`, as no timer runs under a stop
2. Timer runs `bpy.ops.extensions.package_install_files(filepath="<archive>", repo="<repository>", enable_on_install=True)`
3. Breakpoints set by source path stop in the re-imported `register()` and modules, and `{'FINISHED'}` ends the reload
4. Changed compiled module or Blender build -> new process

## [06]-[BRANCHES]

Readings that redirect a session:
- `state: running` after a trigger -> `breakpoints` answers each one's state
    - `pending` -> module not loaded or path unmapped, `evaluate` `sys.modules['<module>'].__file__` names the loaded file
    - `bound` with no stop -> code not reached, the log and Info reports name a failed `poll` or context, breakpoint one caller up
- `bound`, `moved to line <n>` -> loaded copy differs from source, `diff <source file> <loaded file>`, then reinstall
- Stop in a module of another repository -> extension installed twice, `bpy.context.preferences.extensions.repos` names each folder
- Blender MCP call hangs -> a stop holds the main thread, `resume` `wait`, then `continue`
- `pause: no stop in 3 s` -> main thread waits in native code or loops on one line, [CRASH](references/crash.md) names the frame

## [07]-[PROOF_AND_CLEANUP]

Proofs repeat the trigger in the same process:
1. Breakpoint at the corrected line shows the corrected value, and registered state or output shows the result
2. Background runs prove through the shell's exit status, as the session reads `detached` once Blender exits

Cleanup leaves Blender as found:
- Endpoint and its adapter live until Blender exits, and a normal exit removes `<pid>.port` and `<pid>.stacks`
- Files of processes that died, scratch profiles, and run logs go, and a GUI the session opened quits through `blender:host`
