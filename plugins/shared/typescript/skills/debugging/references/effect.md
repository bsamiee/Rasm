# [EFFECT]

## [01]-[STOPS_AND_DEFECTS]

Effect values represent lazy descriptions executed inside the fiber loop, and typed failures propagate as values in place of thrown exceptions:
- Place breakpoints inside `Effect.gen`, `Effect.fn`, `Effect.fnUntraced`, service methods, or callbacks in place of construction sites
- Exception filters never pause on typed Effect failures; break where failures are created or matched
- After async resumption, call frames beneath the generator show `FiberImpl.runLoop`; read active spans for logical call chains

Stop on any fiber ending in an uncaught defect using a conditional launch breakpoint inside the installed `effect` package:
1. Run `realpath node_modules/effect` for `<package>` and `rg -n 'this._exit = exit' <package>/src/internal/effect.ts` for the line
2. Set a conditional launch breakpoint:

```json
{
    "file": "<package>/src/internal/effect.ts",
    "statement": "this._exit = exit",
    "condition": "exit._tag === 'Failure' && exit.cause.reasons.some((reason) => reason._tag === 'Die')"
}
```

3. Evaluate fiber state at the stop:

```js
({
    fiber: this.id,
    reasons: exit.cause.reasons.map((reason) => reason._tag),
    defect: String(exit.cause.reasons.find((reason) => reason._tag === 'Die')?.defect),
});
```

Defects caught before fiber termination never hit `this._exit = exit`; place a breakpoint inside the catching handler.

## [02]-[FIBER_INSPECTION]

Evaluate these expressions at any stop inside a running fiber to inspect its identifier and innermost-first span chain (`<name>:<status>`):

```js
globalThis['~effect/Fiber/currentFiber'].id
((walk) => walk(walk, globalThis['~effect/Fiber/currentFiber'].context.mapUnsafe.get('effect/Tracer/ParentSpan'), 10).join(' <- '))((self, span, left) => (!span || left === 0 ? [] : [`${span.name}:${span.status?._tag}`, ...self(self, span.parent && (span.parent.value ?? (span.parent._tag === 'None' ? undefined : span.parent)), left - 1)]))
```

- Fiber instance fields include `id`, `context`, `cache`, `_parent`, `_children`, `_stack`, and `_exit`
- Spans created by `Effect.fn('<name>')` identify operations with `<anonymous>` JavaScript call frames

## [03]-[FIBER_DIAGNOSTICS]

`FiberDiagnostics` (`effect`) implements a `Supervisor` tracking live fibers, wait primitives, quiet stalls, and unjoined defects:
- Construct with `FiberDiagnostics.make()` inside an Effect or `makeUnsafe()` at startup, installing via `Effect.withSupervisor(main, diagnostics)`
- Call `snapshot(diagnostics)` or `snapshotUnsafe` for live `FiberState` (`Running`, `Pending`, `Blocked` with `blockedOn`) and `stats` for counts
- Read `References.CurrentStackFrame` from `entry.fiber.context` to name fibers created with `Effect.fn`
- Call `watch(diagnostics, { quietFor, onStall })` for stalls: `Running` indicates CPU work, `Pending` external waits, and `Blocked` Effect waits
- Call `settle(diagnostics)` before checking leaked fibers; read `unjoinedDefects` (latest 100 entries) for defects on fibers without waiters

## [04]-[DEVTOOLS]

DevTools packages inspect live runtimes without pausing execution:
- `effect/devtools` (`DevTools.layer(url)`, `layerWebSocket(url)`, `DevToolsServer`) streams fiber spans, metrics, and runtime dumps over WebSocket
- `@effect/ui-devtools` inspects `effect/ui` MVU message logs, model diffs, and time-travel state:
  - Browser apps install `DevTools.layer` (or `DevToolsVite.plugin` from `@effect/ui-devtools/node` for Vite dev servers and `/__workbench/`)
  - Terminal or non-DOM apps import subpath `@effect/ui-devtools/DevToolsHeadless` (`layer` or `layerWebSocket`) and run `effect-ui-devtools`
  - `DevToolsServer.layer({ port: 4774, dispatch })` (`@effect/ui-devtools/node`) serves a loopback viewer and `/mcp` rejecting `Origin` headers
