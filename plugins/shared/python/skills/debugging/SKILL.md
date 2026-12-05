---
name: debugging
description: "Use when debugging Python at runtime (failing test, wrong value, swallowed exception, hang, crash, slow or growing process), covering debugpy environments, pytest stops, exception filters, attaches through pdb, and the interpreter's stack, fault, and profiling tools"
---

# [PYTHON_DEBUGGING]

Covers CPython programs under debugpy and CPython's own stack, fault, and profiling tools. Use `tool:debugging` for the method, session answers, native stacks, crash reports, and the report.

## [01]-[ENVIRONMENT]

Sessions use the interpreter uv selects for the project or the launch's `python` path. Derang resolves debugpy through uv in a separate environment. Test launches need `pytest` in the selected interpreter.

Launch readings:
- `evaluate` `'_pydevd_bundle.pydevd_cython' in __import__('sys').modules` returns `False` when debugpy uses its Python tracer
- Breakpoints work with the Python tracer, with timing differences possible on prerelease or free-threaded interpreters
- `adapter session unconfigured` or `Timed out waiting for debuggee to spawn` with forced lazy imports -> omit `-X lazy_imports=all`
- Set `PYTHON_LAZY_IMPORTS=normal` in `env` if the project enables lazy imports there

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
{"action": "launch", "test": "<file>::<test>", "cwd": "<project>", "args": ["<flags of the failing run>"]}
```

- `test` takes a pytest node id relative to `cwd` (`tests/test_cart.py::TestCart::test_total[0.5]`)
- `args` follow `python -m pytest <test> -x`, repeating a failing run's flags and seed, and `-s` shows a test's prints as they happen

Readings:
- `stopped, exception` with `AssertionError` -> `@py_assert<n>` locals hold each operand pytest's assertion rewrite computed
- `stopped, exception` with `Skipped` -> `pytest.skip` ran, and `resume` `continue` passes it
- Output ending in `passed` -> test passes under the launch's flags: compare seed, flags, and environment with a failing run
- `ERROR: not found` with `collected 0 items` -> check the node id and `cwd`

After the stop:
1. `evaluate` calls code under test in the failing frame with other inputs (`total(prices, 0.2)`), each answer read before any edit
2. Edit the source, then `session` `restart`, as Python runs edited files with no build

## [04]-[LAUNCH]

Scripts launch as `program`, package files as `module` with `cwd` at the project root, and `settings` passes debugpy keys a call lacks:

| [INDEX] | [SETTING]                 | [EFFECT]                                                   |
| :-----: | :------------------------ | :--------------------------------------------------------- |
|  [01]   | `"justMyCode": false`     | Stops and steps in standard library and installed packages |
|  [02]   | `"showReturnValue": true` | Steps over or out list `(return) <function>` among locals  |
|  [03]   | `"pythonArgs": [<flag>]`  | Interpreter flags (`-X dev`)                               |

Breakpoints in library files never stop until `justMyCode` is `false`. Where a call runs decides whether it stops:

| [INDEX] | [CALL]                                               | [STOP]                                           |
| :-----: | :--------------------------------------------------- | :----------------------------------------------- |
|  [01]   | `threading`, `ThreadPoolExecutor`, `anyio.to_thread` | Stops, `read` `threads` names the thread         |
|  [02]   | `subprocess`, `anyio.to_process`                     | Stops under `children: true` as `child <n>`      |
|  [03]   | `concurrent.interpreters`, `anyio.to_interpreter`    | Never stops, so call on main interpreter to stop |
|  [04]   | `async def` under an event loop                      | Stops, tasks read below                          |

Stop readings:
- `evaluate` `[t.get_coro().__qualname__ for t in __import__('asyncio').all_tasks()]` lists tasks of the stopped event loop
- `next` or `step_out` at a `raise` a caller catches runs on to the next stop -> launch again with `env` `{"PYDEVD_USE_SYS_MONITORING": "0"}`
- `PYDEVD_USE_SYS_MONITORING` `0` restores stops in the caller and can slow the program
- `evaluate` with `context` `repl` runs statements, and names they assign join the frame's locals
- `evaluate` without `context` refuses a statement with `SyntaxError`, and `__import__('<module>')` reads a module with no name bound

## [05]-[EXCEPTIONS]

debugpy's exception filters:

| [INDEX] | [FILTER]        | [STOPS_AT]                                                 |
| :-----: | :-------------- | :--------------------------------------------------------- |
|  [01]   | `uncaught`      | Raise ending the program, launch default                   |
|  [02]   | `userUnhandled` | Raise in program code a library catches (executor, server) |
|  [03]   | `raised`        | Every raise in program code, caught ones included          |

- Attach arms no filters by default. Set `exceptions` to `[{"filter": "raised"}]` to stop on a raise
- Services, task runners, and executors catch their handlers' exceptions, so `uncaught` stays silent there and `userUnhandled` stops at the raise
- Failures returned as values raise nothing: a function breakpoint on the code building one, with a `condition` over it, stops there

## [06]-[ATTACH]

Running processes of Python 3.14 or later attach by `pid`, the server starting debugpy inside them. `detach` leaves its port open for later attaches. For Python older than 3.14 or started with `-X disable-remote-debug`, restart under `<python> -m debugpy --listen 127.0.0.1:<port> <script>`. Attach to a listening debugpy with `address` `127.0.0.1:<port>` and `language` `python`.

Attach facts:
- `printf 'p <name>\nw\nq\n' | sudo -n <target> -m pdb -p <pid>` reads one frame without opening a port; `q` leaves the process running
- Use the interpreter from `ps -o command= -p <pid>` as `<target>`
- `import` statements in that `pdb` call bind names in the stopped frame, `__import__` expressions bind none
- Set `settings` to `{"justMyCode": false}` to stop in library code
- Files of another tree (container, remote host) map through `settings` `{"pathMappings": [{"localRoot": "<here>", "remoteRoot": "<there>"}]}`

## [07]-[HANGS]

Read hung processes in order, each read leaving them running:
1. On Python 3.15 or later, `sudo -n <target> -m profiling.sampling dump -a <pid>` prints all Python stacks, including threads inside a C call
2. Python 3.15 or later with asyncio -> `sudo -n <target> -m profiling.sampling dump --async-aware <pid>` prints await chains. Omit `-a`
3. Python 3.14 -> `printf 'w\nq\n' | sudo -n <target> -m pdb -p <pid>` prints the main thread's stack
4. Attach (`[06]`), then `resume` `pause`, which stops nothing while the thread sits in a C call and stops once it returns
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
2. `resume` `continue` to a later hit
3. `evaluate` `[str(s) for s in __import__('tracemalloc').take_snapshot().compare_to(__import__('tracemalloc').kept, 'lineno')[:5]]`
4. `read` `value` with the result's `ref` as `reference` prints each list item separately
