---
name: typescript-debugging
description: "Use when JavaScript or TypeScript misbehaves at runtime or type checking slows down, covering Node probe mode, js-debug launch and attach, ECMA-426 source maps, Effect fibers and DevTools, process timeouts and profiles, Vitest and Playwright diagnostics, browser attach, and native tsc profiling"
---

# [TYPESCRIPT_DEBUGGING]

JavaScript and TypeScript sessions from a first probe to a compiler profile. Use `tool:tool-debugging` for general session control and `typescript:typescript-testing` for suite design.

[REFERENCES]:
- [01]-[EFFECT](references/effect.md): Fiber inspection, defect stops, `FiberDiagnostics`, `effect/devtools`, and `@effect/ui-devtools`
- [02]-[PROFILES](references/profiles.md): Process timeouts, crash reports, CPU and heap profiles, heap snapshots, and open handles
- [03]-[TESTS](references/tests.md): Vitest diagnostics, Playwright traces, and attaching to Node, browser, and Playwright workers
- [04]-[BROWSERS](references/browsers.md): Launching and attaching `pwa-chrome` pages and choosing between CDP and UI DevTools MCP
- [05]-[COMPILER](references/compiler.md): Native `tsc` diagnostics, trace generation, resolution tracing, and Go `pprof` profiling

## [01]-[PROBE]

`node inspect --probe` prints expressions at source locations in one command, without a session:

```bash
node inspect --probe <file>:<line> --expr '<expression>' --cond '<condition>' --max-hit <n> --json --preview -- <node option> <script> <arg>
node inspect --probe <file>:<line> --expr '<expression>' --max-hit 1 --json --pid <pid>
node inspect --probe <file>:<line> --expr '<expression>' --timeout <ms> --port <port>
```

- `<file>` matches a path suffix of loaded script URLs and reads no source map, so built output takes `.js` lines
- Each `--expr` follows its own `--probe`, and probes of one location share a pause and one `--cond`
- `--max-hit` ends the session at any probe's limit, terminating a launched script and resuming an attached process
- Bindings read from the line after their declaration, as a read on it throws `ReferenceError`
- `--pid` starts the inspector by `SIGUSR1`, and `--port` reaches one that already listens

## [02]-[LAUNCH_AND_ATTACH]

js-debug sets `NODE_OPTIONS` to `--require <js-debug>/bootloader.js --inspect-publish-uid=http`, which descendant Node processes inherit:
- Program 0 is the adapter session, program 1 the entry process, and worker threads are `child <n>` (`children: true` follows child processes)
- Type-stripped `.ts` entries run as `node <entry>.ts`, transpiled packages from built `.js` with breakpoints in `.ts` sources
- Running processes attach by `pid`, `address` (`127.0.0.1:<port>` of `--inspect` or `--inspect-wait`), or `websocket` (`webSocketDebuggerUrl`)
- `--experimental-worker-inspection`, `--experimental-network-inspection`, and `--experimental-storage-inspection` add inspector domains
- Single-executable apps attach by `pid`, or start under `NODE_OPTIONS=--inspect=127.0.0.1:<port>` when built with `execArgvExtension: 'env'`
- Single-executable breakpoints go at the `main` path of their config, or on a temporary `debugger` statement in a rebuild
- Logpoints in type-stripped `.ts` files are set before launch, as one set after load evaluates twice
- Line and statement breakpoints cover functions, as js-debug refuses function breakpoints
- Top-level ESM throws stop under `[{"filter": "all"}]`, as `uncaught` can miss them
- Inspector runs drop `--process-timeout`, which Node refuses beside `--inspect-publish-uid`
- Outer variables that throw `ReferenceError` at a stop evaluate in their declaring `frame`, as V8 keeps only captured bindings

## [03]-[SOURCE_MAPS]

Breakpoints bind in `.ts` sources by what each script's emit left:

| [INDEX] | [SCRIPT]                                 | [BINDS]                                                                     |
| :-----: | :--------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | Type-stripped `.ts` run directly in Node | Yes, line positions stay unchanged                                          |
|  [02]   | Built output with linked or inline map   | Yes, including `node_modules`                                               |
|  [03]   | Map naming another source root           | With `settings.sourceMapPathOverrides` `{"<map root>/*": "<local root>/*"}` |
|  [04]   | Map missing `sourceMappingURL` comment   | Never, even with `outFiles`                                                 |
|  [05]   | Output without map                       | On `.js` lines alone                                                        |
|  [06]   | Symlinked `node_modules` package         | At the path `realpath node_modules/<package>` prints                        |

Unbound breakpoints trace in order:
1. Run `tail -c 200 <script> | rg -o 'sourceMappingURL=.*'` to confirm a linked or inline map
2. Run `jq -c --argjson n 3 '{sourceRoot, sources: .sources[:$n]}' <map>` to confirm sources resolve from the map's folder
3. Read stop frame paths: a relative path is an unresolved source, a stale value an old build

Stacks and lookups outside a session:
- `--enable-source-maps` maps error stacks, reading original function names from ECMA-426 `scopes`, and `setSourceMapsSupport` switches it at run time
- `findSourceMap(path)` (`node:module`) returns a loaded map, `findOrigin(line, column)` counting from 1 and `findEntry` offsets from 0
