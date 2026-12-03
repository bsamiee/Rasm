---
name: debugging
description: "Use when JavaScript or TypeScript misbehaves at runtime in Node, a browser page, a worker, a test runner, or a single executable and its cause is unproven, covering js-debug launch and attach routes, child programs, source maps, exception filters, Node's probe mode, and the evidence Node writes"
---

# [TYPESCRIPT_DEBUGGING]

Covers programs V8's inspector serves, debugged under js-debug. Use `tool:debugging` for the method and session answers, and `typescript:testing` for suite design.

[REFERENCES]:
- [01]-[TESTS](references/tests.md): Vitest in Node and browser mode, Playwright specs and their pages, and traces
- [02]-[BROWSERS](references/browsers.md): Pages a debug browser opens, and pages of a browser already running
- [03]-[NX](references/nx.md): Nx inference plug-ins and executors
- [04]-[EFFECT](references/effect.md): Effect fibers, spans, failures, and defects
- [05]-[PROFILES](references/profiles.md): Crash reports, CPU and heap profiles, heap snapshots, and open handles

## [01]-[ROUTES]

Each question takes one route:

| [INDEX] | [QUESTION]                                   | [ROUTE]                  |
| :-----: | :------------------------------------------- | :----------------------- |
|  [01]   | Value at known lines of a Node script        | Probe (`[07]`)           |
|  [02]   | Script, CLI, or server started for the debug | Launch (`[03]`)          |
|  [03]   | Node process or single executable running    | Attach (`[04]`)          |
|  [04]   | Failing Vitest test or Playwright spec       | `references/tests.md`    |
|  [05]   | Page or a script it loads                    | `references/browsers.md` |
|  [06]   | Nx plug-in or executor                       | `references/nx.md`       |
|  [07]   | Wrong value or defect inside Effect          | `references/effect.md`   |
|  [08]   | Slow, leaking, crashed, or unending process  | `references/profiles.md` |

## [02]-[ADAPTER]

js-debug's DAP server runs under the project's Node:
- `dapDebugServer.js` sits in folder `js-debug/src` of js-debug release asset `js-debug-dap-<version>.tar.gz`
- Launched processes carry `--require <js-debug>/bootloader.js --inspect-publish-uid=http` in `NODE_OPTIONS`, which every Node process they start inherits

## [03]-[LAUNCH]

Launches take the entry as `program` and breakpoints in `.ts` sources:
- Program 0 is js-debug's own session, and the Node process, its worker threads, and followed processes are `child <n>` rows in start order
- `children: true` follows processes the program forks or spawns (test workers, plug-in workers, executors), and worker threads follow without it
- Runners and CLIs reading configuration from the project root take `cwd` `<project>`
- `.ts` entries run where `node <entry>.ts` runs, and other TypeScript runs from its built `.js` with breakpoints in the `.ts` sources

## [04]-[ATTACH]

Running processes attach by `pid` with `wait_seconds` 3, answering `running` with row `child 1` once js-debug attached:
- Requests sent before row `child 1` appears run past every breakpoint
- Breakpoint rows of an attached process read `pending` until the line first runs
- PID attach finds the process's inspector. If activation fails, start Node with `--inspect=127.0.0.1:<free-port>` and attach by PID or address
- Code that runs at startup starts under `--inspect-wait=127.0.0.1:<port>`, which holds the process until a client attaches, and the attach binds `breakpoints` before its first line
- `websocket` `<webSocketDebuggerUrl>` attaches one target of the port's `/json/list`
- Single executables attach by `pid`, or start under `NODE_OPTIONS=--inspect=127.0.0.1:<port>`
- Frames of an executable's embedded entry read `<node_internals>/<main>`, `<main>` naming `main` of its build configuration, and no breakpoint binds there
- Embedded entries stop at a `debugger` statement rebuilt into them, and probe `<main>:<line>` reads their values

## [05]-[STOPS]

js-debug takes conditions, hit counts, and logpoints, and refuses function breakpoints:
- Set logpoints in Node's type-stripped `.ts` files on launch. js-debug 1.140.1 can evaluate expressions twice if added after the file loads
- Exception filters are `all` and `uncaught`, none armed by default: `exceptions: ["uncaught"]` stops on an uncaught throw or rejection, `["all"]` on every throw
- Top-level throws of an ES module stop under `uncaught` as `Paused on promise rejection` inside `node:internal/modules/esm`, and under `all` at the throw
- Snapshot locals hold the innermost block scope, and `read` `scopes` lists function, closure, module, and global scopes by ref

## [06]-[SOURCE_MAPS]

Breakpoints in `.ts` sources bind by what built the script, and js-debug pauses each script until its map loads, so first lines bind too:

| [INDEX] | [SCRIPT]                                 | [BINDS]                                                                       |
| :-----: | :--------------------------------------- | :---------------------------------------------------------------------------- |
|  [01]   | `.ts` Node runs itself                   | Yes, as type stripping keeps every position                                   |
|  [02]   | Output with a linked or inline map       | Yes, inside `node_modules` too                                                |
|  [03]   | Map whose `sources` name another root    | With `settings` `sourceMapPathOverrides` `{"<map root>/*": "<local root>/*"}` |
|  [04]   | Map without a `sourceMappingURL` comment | Never, `outFiles` included                                                    |
|  [05]   | No map                                   | On `.js` lines alone                                                          |
|  [06]   | Package under a symlinked `node_modules` | At the path `realpath node_modules/<package>` prints                          |

Checks of one script, in order:
1. `tail -c 200 <script> | rg -o 'sourceMappingURL=.*'` prints the map, nothing meaning row `[04]` or `[05]`
2. `jq -c '{sourceRoot, sources: .sources[:3]}' <map>` prints paths that resolve from the map's folder, else row `[03]`
3. Frame paths of a stop name the source js-debug resolved, a relative path meaning its map names no local file

Error stacks in program output name `.js` lines unless the program runs with `--enable-source-maps`, which binds no breakpoint.

## [07]-[PROBE]

Node releases whose `node inspect --help` lists `--probe` read values at lines with no session:

```bash
node inspect --probe <file>:<line> --expr '<expression>' --cond '<condition>' --max-hit <n> --json --timeout 5000 -- <script> <argument>
node inspect --probe <file>:<line> --expr '<expression>' --max-hit 1 --json --pid <pid>
```

- `<file>` matches a suffix of a loaded script's URL and never a source map, so built output takes its `.js` line
- Each `--expr` follows its own `--probe`, probes on one line sharing one pause, and an `--expr` first answers `Unexpected --expr before --probe`
- `results` hold `hit` events with `result.value`, then `completed`, `timeout`, or `miss` with the `pending` probes that never bound
- `--max-hit` ends a launched program at its limit and resumes an attached one, and `--pid` opens the inspector with `SIGUSR1` itself

## [08]-[BRANCHES]

- Launch ends with no stop -> checks of `[06]`, then `children: true` where the line runs in a forked process
- Stop shows values from before an edit -> built output older than its source runs: rebuild, then launch again
- Output `either --process-timeout or --inspect-publish-uid can be used, not both` -> `--process-timeout` in the run's `NODE_OPTIONS` or arguments refuses every inspector, so the debug run drops it
- Evaluation of an outer variable answers `ReferenceError: <name> is not defined` -> V8 keeps only variables a closure reads, so `evaluate` takes `frame` of the declaring function
- `node` or `dapDebugServer.js` missing from the project's PATH -> `[02]`
