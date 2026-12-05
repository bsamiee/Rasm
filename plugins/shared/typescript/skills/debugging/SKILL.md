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

js-debug runs under the project's Node, and launched processes hold `--require <js-debug>/bootloader.js --inspect-publish-uid=http` in `NODE_OPTIONS`, which every Node process they start inherits.

## [03]-[LAUNCH]

Launches take the entry as `program` and breakpoints in `.ts` sources:
- Program 0 is js-debug's adapter session. Program 1 is the first target, and workers and followed processes appear as `child <n>` rows
- `children: true` follows processes the program forks or spawns (test workers, plug-in workers, executors), and worker threads follow without it
- Runners and CLIs reading configuration from the project root take `cwd` `<project>`
- `.ts` entries run where `node <entry>.ts` runs, and other TypeScript runs from its built `.js` with breakpoints in the `.ts` sources

## [04]-[ATTACH]

Running processes attach by `pid`. If the answer is `state: running`, use `read` `threads` to check for program 1 before sending a trigger:
- Read `breakpoints` for bindings in loaded sources
- PID attach finds the target's inspector or activates it on demand
- Inspector activation fails -> start Node with `--inspect=127.0.0.1:<port>`, then attach by `pid` or `address` with `language` `javascript`
- Start under `--inspect-wait=127.0.0.1:<port>` to hold startup until attach. Supply `breakpoints` on attach to bind before the first line
- `websocket` `<webSocketDebuggerUrl>` attaches one target of the port's `/json/list`
- Single executables attach by `pid`. When built with `execArgvExtension: "env"`, start under `NODE_OPTIONS=--inspect=127.0.0.1:<port>`
- Use the build configuration's `main` path for embedded entry breakpoints and probes
- When an embedded entry breakpoint stays pending, rebuild with a `debugger` statement at the line to inspect

## [05]-[STOPS]

js-debug takes conditions, hit counts, and logpoints, and refuses function breakpoints:
- Set logpoints in Node's type-stripped `.ts` files on launch. js-debug 1.140.1 can evaluate expressions twice if added after the file loads
- Exception filters are `all` and `uncaught`, none armed by default: `uncaught` stops on an uncaught throw or rejection, `all` on every throw
- Set `exceptions` to `[{"filter": "all"}]` to stop at top-level ES module throws. `uncaught` can miss them
- Stop snapshots include locals with their scope names when needed. Use `read` `scopes` to list every scope and its ref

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
- PID probes require `node inspect --help` to list `--pid` under probe options. `--pid` opens the inspector with `SIGUSR1` when needed
- Use `--port <port>` for a PID probe when the target sets a custom inspector port
- `--max-hit` ends a launched program at its limit and resumes an attached one

## [08]-[BRANCHES]

- Launch ends with no stop -> checks of `[06]`, then `children: true` where the line runs in a forked process
- Stop shows values from before an edit -> built output older than its source runs: rebuild, then launch again
- `either --process-timeout or --inspect-publish-uid can be used, not both`: remove `--process-timeout` from this run's `NODE_OPTIONS` or arguments
- If an outer variable gives `ReferenceError`, evaluate in the declaring function's `frame`. V8 only retains variables the closure reads
