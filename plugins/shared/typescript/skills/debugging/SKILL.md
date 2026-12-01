---
name: debugging
description: "Use when JavaScript or TypeScript misbehaves at runtime in Node, a browser page, a worker, a test runner, or a single executable and its cause is unproven, covering js-debug launch and attach routes, child programs, source maps, exception filters, Node's probe mode, and the evidence Node writes"
---

# [TYPESCRIPT_DEBUGGING]

Covers programs V8's inspector serves, debugged under language `javascript` of server `debugger`, which drives js-debug. Use `tool:debugging` for the method and the server's five tools, and `typescript:testing` for suite design.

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

Server `debugger` starts js-debug's DAP server under the project's Node:
- `node` and `dapDebugServer.js` resolve on the PATH `mise env` gives in the program's folder, or in `cwd` when given, and on the server's own PATH where mise is absent
- `dapDebugServer.js` sits in folder `js-debug/src` of js-debug release asset `js-debug-dap-<version>.tar.gz`
- Launched processes carry `--require <js-debug>/bootloader.js --inspect-publish-uid=http` in `NODE_OPTIONS`, which every Node process they start inherits
- `settings` lays js-debug launch or attach keys over the generated configuration (`runtimeArgs`, `sourceMapPathOverrides`, `type`), and `null` removes a generated key

## [03]-[LAUNCH]

Launches take the entry and the breakpoints that bind before its first line:

```json
{
    "action": "launch",
    "language": "javascript",
    "program": "<absolute entry>",
    "args": ["<argument>"],
    "cwd": "<project folder>",
    "breakpoints": [{ "file": "<absolute source>.ts", "statement": "<text of the line>" }]
}
```

Answers name programs by number:
- Program 0 is js-debug's own session, and the Node process, its worker threads, and followed processes are `child <n>` rows in start order
- `children: true` follows processes the program forks or spawns (test workers, plug-in workers, executors), and worker threads follow without it
- Stops name their `program <n>`, and `read`, `evaluate`, and `resume` reach the stopped program
- `evaluate` while nothing is stopped takes `target: 1`, as program 0 answers no evaluation and the call waits until cancelled
- `cwd` defaults to the program's folder, so a runner or CLI that reads its configuration from the project root takes `cwd`
- `.ts` entries run where `node <entry>.ts` runs, and other TypeScript runs from its built `.js` with breakpoints in the `.ts` sources

## [04]-[ATTACH]

Attach by `pid` dials `localhost:9229` and sends no signal, so a running process takes an inspector first:
1. `ps -o command= -p <pid>` shows an `--inspect=<host>:<port>` it started with, else `kill -USR1 <pid>` opens one at `127.0.0.1:9229` or the port its `--inspect-port` names
2. `curl -s http://127.0.0.1:<port>/json/list | jq -c '.[] | {type, title, url, webSocketDebuggerUrl}'` lists the target, an empty answer meaning no inspector listens
3. `session` `{"action": "attach", "language": "javascript", "address": "127.0.0.1:<port>", "breakpoints": [...], "wait_seconds": 3}` answers `running` with row `child 1` once js-debug attached
4. Request or action that reaches the line, then `resume` `{"action": "wait"}`
5. `session` `{"action": "detach"}` answers `program: left running`, and the next request the process answers proves it

Attach facts:
- Requests sent before row `child 1` appears run past every breakpoint
- Breakpoint rows of an attached process read `pending` until the line first runs
- `kill -USR1` opens nothing under `--disable-sigusr1` or while another process holds the port, so the process restarts under `--inspect=127.0.0.1:<port>`
- Code that runs at startup starts under `--inspect-wait=127.0.0.1:<port>`, which holds the process until a client attaches, and the attach binds `breakpoints` before its first line
- `websocket` `<webSocketDebuggerUrl>` attaches one target of the port's `/json/list`
- Single executables open an inspector on `kill -USR1 <pid>`, or at start through `NODE_OPTIONS=--inspect=127.0.0.1:<port>`
- Frames of an executable's embedded entry read `<node_internals>/<main>`, `<main>` naming `main` of its build configuration, and no breakpoint binds there
- Embedded entries stop at a `debugger` statement rebuilt into them, and probe `<main>:<line>` reads their values

## [05]-[STOPS]

js-debug declares conditions, hit counts, and logpoints, and refuses function breakpoints (`refused: function-breakpoints undeclared`):
- Rows read `bound` beside js-debug's message `Unbound breakpoint`, which program 0 answers for every line, so the state word and `stopped <n> times` decide
- Exception filters are `all` and `uncaught`, none armed by default: `exceptions: ["uncaught"]` stops on an uncaught throw or rejection, `["all"]` on every throw
- Top-level throws of an ES module stop under `uncaught` as `Paused on promise rejection` inside `node:internal/modules/esm`, and under `all` at the throw
- Snapshot locals hold the innermost block scope, and `read` `{"of": "scopes"}` lists function, closure, module, and global scopes by ref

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
- Adapter output `Could not connect to debug target at http://localhost:9229` -> no inspector listens there, step 1 of `[04]`
- `missing: node` or `missing: dapDebugServer.js` -> `[02]`
- `stop: unread, <cause>` -> `read` `{"of": "frames"}` reads the stop's frames alone
