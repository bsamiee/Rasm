---
name: debugging
description: "Use when JavaScript or TypeScript misbehaves at runtime or type checking slows down, covering Node probe mode, js-debug launch and attach, ECMA-426 source maps, Effect fibers and DevTools, process timeouts and profiles, Vitest and Playwright diagnostics, browser attach, and native tsc profiling"
---

# [TYPESCRIPT_DEBUGGING]

Covers V8 inspector sessions under js-debug, Node probe mode, source map resolution, Effect diagnostics, and TypeScript compiler profiling. Use `tool:debugging` for general session control and `typescript:testing` for suite design.

[REFERENCES]:
- [01]-[EFFECT](references/effect.md): Fiber inspection, defect stops, `FiberDiagnostics`, `effect/devtools`, and `@effect/ui-devtools`
- [02]-[PROFILES](references/profiles.md): Process timeouts, crash reports, CPU and heap profiles, heap snapshots, and open handles
- [03]-[TESTS](references/tests.md): Vitest diagnostics, Playwright traces, and attaching to Node, browser, and Playwright workers
- [04]-[BROWSERS](references/browsers.md): Launching and attaching `pwa-chrome` pages and choosing between CDP and UI DevTools MCP
- [05]-[COMPILER](references/compiler.md): Native `tsc` diagnostics, trace generation, resolution tracing, and Go `pprof` profiling

## [01]-[PROBE]

`node inspect --probe` evaluates expressions at source locations non-interactively without starting a REPL or debugger session:

```bash
node inspect --probe <file>:<line>[:<col>] --expr '<expression>' --cond '<condition>' --max-hit <n> --preview --json --timeout 5000 -- <script> <arg>
node inspect --probe <file>:<line>[:<col>] --expr '<expression>' --max-hit 1 --json --pid <pid>
node inspect --probe <file>:<line>[:<col>] --expr '<expression>' --host 127.0.0.1 --port 9229
```

Probe rules:
- `<file>` matches a path-separator suffix of loaded script URLs without reading source maps (use `.js` lines for built output); positions are 1-based
- Place `--expr` immediately after its `--probe`; same-location probes share one pause and evaluate in argument order
- `--max-hit` scopes per `--probe`/`--expr` pair, terminating launched scripts or resuming attached processes once any probe reaches its limit
- `--cond` scopes per location and must match across same-location probes
- Avoid probing `let` or `const` bindings at their declaration line; temporal dead zone reads throw `ReferenceError`
- `--preview` embeds V8 object previews in `--json` output; `--pid` activates an inactive inspector via `SIGUSR1` (`--port` sets custom ports)
- `--timeout` (30000 ms default) bounds startup, binding, and capture; pass `--` before Node flags meant for the target script

## [02]-[LAUNCH_AND_ATTACH]

js-debug launches Node with `--require <js-debug>/bootloader.js --inspect-publish-uid=http` in `NODE_OPTIONS`, inherited by descendant Node processes:
- Program 0 is adapter session, program 1 is entry process, and worker threads appear as `child <n>` (`children: true` follows child processes)
- Run type-stripped `.ts` entries directly with `node <entry>.ts`; run transpiled packages from built `.js` with breakpoints in `.ts` sources
- Attach running processes by `pid`, `address` (`127.0.0.1:<port>` with `--inspect` or `--inspect-wait`), or `websocket` (`webSocketDebuggerUrl`)
- Enable extra inspector domains via `--experimental-worker-inspection`, `--experimental-network-inspection`, and `--experimental-storage-inspection`
- Attach single-executable apps by `pid` or start `execArgvExtension: 'env'` binaries under `NODE_OPTIONS=--inspect=127.0.0.1:<port>`
- Place single-executable breakpoints at the config `main` path (or rebuild with a temporary `debugger` statement)
- Set logpoints in type-stripped `.ts` files before launch to prevent double evaluation after load; js-debug rejects function breakpoints
- Exception filters are `all` and `uncaught` (off by default); set `[{"filter": "all"}]` for top-level ESM throws (`uncaught` can miss them)
- Remove `--process-timeout` from `NODE_OPTIONS` or arguments during inspector runs; Node refuses `--process-timeout` beside `--inspect-publish-uid`
- When an outer variable throws `ReferenceError` at a stop, evaluate inside the declaring `frame`; V8 retains only closure-captured bindings

## [03]-[SOURCE_MAPS]

Breakpoints bind to `.ts` sources according to emit settings; js-debug pauses scripts until maps load to bind first lines:

| [INDEX] | [SCRIPT]                                 | [BINDS]                                                                     |
| :-----: | :--------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Type-stripped `.ts` run directly in Node | Yes, line positions stay unchanged                                          |
|  [02]   | Built output with linked or inline map   | Yes, including `node_modules`                                               |
|  [03]   | Map naming another source root           | With `settings.sourceMapPathOverrides` `{"<map root>/*": "<local root>/*"}` |
|  [04]   | Map missing `sourceMappingURL` comment   | Never, even with `outFiles`                                                 |
|  [05]   | Output without map                       | On `.js` lines alone                                                        |
|  [06]   | Symlinked `node_modules` package         | At the path `realpath node_modules/<package>` prints                        |

Verify map binding in order:
1. Run `tail -c 200 <script> | rg -o 'sourceMappingURL=.*'` to confirm a linked or inline map exists
2. Run `jq -c '{sourceRoot, sources: .sources[:3]}' <map>` to confirm paths resolve from the map directory
3. Inspect stop frame paths; relative paths indicate unresolved local files and stale values indicate unbuilt output

Runtime stack trace mapping and programmatic lookup:
- `--enable-source-maps` maps runtime error stacks lazily, decoding ECMA-426 `scopes` and `ranges` for original function names
- Toggle source maps programmatically with `setSourceMapsSupport(enabled, options)` and inspect state via `getSourceMapsSupport()` (`node:module`)
- Call `findSourceMap(path)` (`node:module`) for loaded maps; use `findOrigin(line, col)` (1-based) and `findEntry(lineOffset, colOffset)` (0-based)
