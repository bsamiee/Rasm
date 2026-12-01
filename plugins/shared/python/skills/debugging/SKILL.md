---
name: debugging
description: "Use when debugging Python at runtime (failing test, wrong value, swallowed exception, hang, crash, slow or growing process), covering debugpy environments, pytest stops, exception filters, attaches through pdb, and the interpreter's stack, fault, and profiling tools"
---

# [PYTHON_DEBUGGING]

Covers CPython programs under debugpy through `debugger` server tools (`session`, `breakpoints`, `resume`, `read`, `evaluate`) and under CPython's own stack, fault, and profiling tools. Use `tool:debugging` for the method every defect takes, calls all languages share, native stacks, crash reports, and reports.

## [01]-[ENVIRONMENT]

Launches run debugpy's adapter and their program under one interpreter, first match of:
1. `python` of the `session` call
2. Environment `uv sync --script` builds for a file holding `# /// script` metadata
3. Interpreter `uv python find` prints in `cwd`, else in the program's folder

Chosen interpreters import `debugpy`, and `pytest` for test launches: projects list both in their development group (`uv add --dev debugpy pytest`), scripts list `debugpy` in their `dependencies`. `uv python find` prefers a `VIRTUAL_ENV` set in the server's environment over a project's `.venv`, so first stops take `evaluate` `{"expression": "__import__('sys').executable"}`:
- `<project>/.venv/bin/python` -> go on
- Another path -> `session` `{"action": "detach"}`, then launch again with `python` `<project>/.venv/bin/python`

Launch readings:
- `session not started` with `No module named 'debugpy'` -> add `debugpy` to the named interpreter's environment
- `tracer: pure python` -> debugpy holds no compiled tracer for this interpreter (prerelease, free-threaded build): stops hold, timing defects can move
- `session not started` after 60 s with `Timed out waiting for debuggee to spawn` -> process-wide lazy imports stopped debugpy's startup: launch with `env` `{"PYTHON_LAZY_IMPORTS": "normal"}`, no `-X lazy_imports=all`

## [02]-[ROUTES]

| [INDEX] | [SYMPTOM]                                   | [ROUTE] |
| :-----: | :------------------------------------------ | :------ |
|  [01]   | Failing test                                | `[03]`  |
|  [02]   | Wrong value in a script, module, or service | `[04]`  |
|  [03]   | Exception caught, logged, or returned       | `[05]`  |
|  [04]   | Wrong value in a running process            | `[06]`  |
|  [05]   | Hung process                                | `[07]`  |
|  [06]   | Dead process                                | `[08]`  |
|  [07]   | Slow or growing process                     | `[09]`  |

## [03]-[TESTS]

Failing tests stop where they fail, with no breakpoint set:

```json
{"action": "launch", "language": "python", "test": "<file>::<test>", "cwd": "<project>", "args": ["<flags of the failing run>"]}
```

- Server runs `python -m pytest <test> -x <args>` in `cwd` and arms `uncaught` and `userUnhandled`, so a failing `assert` or a raise leaving the test stops at its line
- `test` takes a pytest node id relative to `cwd` (`tests/test_cart.py::TestCart::test_total[0.5]`)
- `args` repeats a failing run's flags and seed, and `-s` shows a test's prints as they happen
- `breakpoints` of a launch stop earlier than the failing line

Readings:
- `stopped, exception` with `AssertionError` -> `@py_assert<n>` locals hold each operand pytest's assertion rewrite computed
- `stopped, exception` with `Skipped` -> `pytest.skip` ran, and `resume` `{"action": "continue"}` passes it
- Output ending in `passed` -> test passes under the launch's flags: compare seed, flags, and environment with a failing run
- Output holding `collected 0 items` -> node id names no test under `cwd`

After the stop:
1. `evaluate` calls code under test in the failing frame with other inputs (`total(prices, 0.2)`), each answer read before any edit
2. Edit the source, then `session` `{"action": "restart"}`, as Python reads edited files with no build

## [04]-[LAUNCH]

Scripts launch as `program`, package files as `module` with `cwd` at the project root, and `settings` passes debugpy keys a call lacks:

| [INDEX] | [SETTING]                 | [EFFECT]                                                   |
| :-----: | :------------------------ | :--------------------------------------------------------- |
|  [01]   | `"justMyCode": false`     | Stops and steps in standard library and installed packages |
|  [02]   | `"showReturnValue": true` | Steps over or out list `(return) <function>` among locals  |
|  [03]   | `"pythonArgs": [<flag>]`  | Interpreter flags (`-X dev`)                               |

Breakpoints in library files never stop until `justMyCode` is `false`. Where a call runs decides whether it stops:

| [INDEX] | [CALL]                                               | [STOP]                                             |
| :-----: | :--------------------------------------------------- | :------------------------------------------------- |
|  [01]   | `threading`, `ThreadPoolExecutor`, `anyio.to_thread` | Stops, `read` `{"of": "threads"}` names the thread |
|  [02]   | `subprocess`, `anyio.to_process`                     | Stops under `children: true` as `program <n>`      |
|  [03]   | `concurrent.interpreters`, `anyio.to_interpreter`    | Never stops, so call on main interpreter to stop   |
|  [04]   | `async def` under an event loop                      | Stops, tasks read below                            |

Stop readings:
- `evaluate` `[t.get_coro().__qualname__ for t in __import__('asyncio').all_tasks()]` lists tasks of the stopped event loop
- `next` or `step_out` at a `raise` a caller catches runs on to the next stop -> launch again with `env` `{"PYDEVD_USE_SYS_MONITORING": "0"}`
- `PYDEVD_USE_SYS_MONITORING` `0` lands such steps in the caller's `except`, and every call runs slower
- `evaluate` with `context` `repl` runs statements, and names they assign join the frame's locals
- `evaluate` without `context` refuses a statement with `SyntaxError`, and `__import__('<module>')` reads a module with no name bound

## [05]-[EXCEPTIONS]

debugpy declares exception filters below, set by `exceptions` of a launch or attach, or by `breakpoints` `{"exceptions": [<filter>]}`:

| [INDEX] | [FILTER]        | [STOPS_AT]                                                 |
| :-----: | :-------------- | :--------------------------------------------------------- |
|  [01]   | `uncaught`      | Raise ending the program, launch default                   |
|  [02]   | `userUnhandled` | Raise in program code a library catches (executor, server) |
|  [03]   | `raised`        | Every raise in program code, caught ones included          |

- Attaches arm no filter, so an attach states `exceptions` `["uncaught", "userUnhandled"]`
- Services, task runners, and executors catch their handlers' exceptions, so `uncaught` stays silent there and `userUnhandled` stops at the raise
- Failures returned as values raise nothing: a function breakpoint on the code building one, with a `condition` over it, stops there

## [06]-[ATTACH]

`session` attaches debugpy by `address` alone and refuses a Python `pid`, so a running process opens a port first:
1. Process started under `<python> -m debugpy --listen 127.0.0.1:<port> <script>`, or calling `debugpy.listen` -> step 4
2. `ps -o command= -p <pid>` names `<target>`, the process's interpreter, Python 3.14 or later
3. Command below prints `('127.0.0.1', <port>)`
4. `session` `{"action": "attach", "language": "python", "address": "127.0.0.1:<port>", "exceptions": ["uncaught", "userUnhandled"]}`, with `breakpoints`
5. `resume` `{"action": "wait"}`, then reads
6. `session` `{"action": "detach"}` leaves the process running, its port open for later attaches

```bash
printf '%s\n' "__import__('debugpy').listen(('127.0.0.1', 0))" q | sudo -n <target> -m pdb -p <pid>
```

Readings of step 3:
- `No module named 'debugpy'` -> run the form below, `<python>` holding debugpy for the process's minor
- `insufficient permissions` without `sudo -n` -> run under `sudo -n`, as macOS refuses an ordinary account
- `insufficient permissions` under `sudo -n` -> process runs with `-X disable-remote-debug` or `PYTHON_DISABLE_REMOTE_DEBUG`: restart it under `debugpy --listen`
- `Can't send commands from a Python 3.14 process to a Python 3.15 process` -> name `<target>` of the process's own minor
- `unrecognized arguments: -p`, or a target older than 3.14 -> restart the process under `debugpy --listen`
- `debugpy.listen() has already been called` -> process holds the port an earlier `listen` printed, so attach there
- Nothing printed yet -> process sits in a C call and answers at its next bytecode

```bash
site=$(<python> -c 'import debugpy, pathlib; print(pathlib.Path(debugpy.__file__).parent.parent)')
printf '%s\n' "__import__('sys').path.append('$site')" "__import__('debugpy').listen(('127.0.0.1', 0))" q |
    sudo -n <target> -m pdb -p <pid>
```

Attach facts:
- `printf 'p <name>\nw\nq\n' | sudo -n <target> -m pdb -p <pid>` reads one frame with no port, and `q` leaves the process running
- `import` statements in that `pdb` call bind names in the stopped frame, `__import__` expressions bind none
- Attaches by `address` run with `justMyCode` off
- Files of another tree (container, remote host) map through `settings` `{"pathMappings": [{"localRoot": "<here>", "remoteRoot": "<there>"}]}`

## [07]-[HANGS]

Read hung processes in order, each read leaving them running:
1. `sudo -n <target> -m profiling.sampling dump -a <pid>` prints every thread's Python stack from outside, threads inside a C call included, from Python 3.15
2. `dump --async-aware` prints each asyncio task's await chain in place of event loop frames
3. Python 3.14 -> `printf 'w\nq\n' | sudo -n <target> -m pdb -p <pid>` prints the main thread's stack
4. Attach (`[06]`), then `resume` `{"action": "pause"}`: `pause: no stop in 3 s` means the thread sits in a C call and stops once it returns
5. Frames ending in a C extension -> native stack by `tool:debugging`

Hangs that recur dump their stacks at a deadline:
- `<python> -m pytest -o faulthandler_timeout=<seconds> <test>` prints every thread's stack once a test runs past it
- `faulthandler.dump_traceback_later(<seconds>, exit=True)` at a program's entry prints every thread's stack and ends the process

## [08]-[CRASHES]

Deaths by exception stop under a launch, as `uncaught` holds the raise with live locals. Deaths by signal (segmentation fault, abort inside a C extension) read in order:
1. `<python> -X faulthandler <script>` prints each thread's Python stack, then from Python 3.14 the C stack by symbol and offset
2. `<python> -X dev <script>` adds debug hooks on memory allocators, `ResourceWarning`, and asyncio debug mode to the fault handler
3. Crash report of the process -> `tool:debugging`

- Programs calling `faulthandler.enable(file=<file>)` write their dump to `<file>` in place of standard error

## [09]-[PROFILES]

Profiles name the frame spending time or memory, and a breakpoint there reads its values:

| [INDEX] | [QUESTION]                          | [COMMAND]                                                             |
| :-----: | :---------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Where a running process spends time | `sudo -n <target> -m profiling.sampling attach -d <seconds> -a <pid>` |
|  [02]   | Which calls a program makes         | `<python> -m profiling.tracing -s tottime <script>`                   |
|  [03]   | What imports cost                   | `<python> -X importtime <script>`                                     |
|  [04]   | Which lines hold growing memory     | `tracemalloc` between stops, below                                    |

- `profiling.sampling` prints a pstats table, and `--mode cpu` keeps samples on a CPU in place of the `wall` default that counts waiting threads
- `profiling.tracing` is `cProfile` before Python 3.15, with the same options
- Use `python:coding` for reading `-X importtime`

Memory growth reads `tracemalloc` between an early and a later hit of one breakpoint, launched with `env` `{"PYTHONTRACEMALLOC": "<frames>"}`:
1. Early hit: `evaluate` `setattr(__import__('tracemalloc'), 'kept', __import__('tracemalloc').take_snapshot())`
2. `resume` `{"action": "continue"}` to a later hit
3. `evaluate` `[str(s) for s in __import__('tracemalloc').take_snapshot().compare_to(__import__('tracemalloc').kept, 'lineno')[:5]]`
4. `read` `{"of": "value", "reference": <ref>}` prints each line whole, as the result cuts long paths
