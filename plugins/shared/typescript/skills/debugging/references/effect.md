# [EFFECT]

## [01]-[STOPS_AND_DEFECTS]

Effects run inside the fiber loop after their construction, and typed failures pass as values:
- Breakpoints go inside `Effect.gen`, `Effect.fn`, and callback bodies, as a construction site runs before the fiber does
- Typed failures stop where they are created or matched, as exception filters see thrown errors alone
- Frames below a resumed generator are `FiberImpl.runLoop`, and its span chain is the logical call chain

Conditional breakpoints in the installed `effect` package stop each fiber that ends in a defect:
1. Run `realpath node_modules/effect` for `<package>`
2. Set this launch breakpoint:

```json
{
    "file": "<package>/src/internal/effect.ts",
    "statement": "this._exit = exit",
    "condition": "exit._tag === 'Failure' && exit.cause.reasons.some((reason) => reason._tag === 'Die')"
}
```

3. Evaluate the fiber and its defects at the stop:

```js
({ fiber: this.id, defects: exit.cause.reasons.filter(({ _tag }) => _tag === 'Die').map(({ defect }) => String(defect)) });
```

Defects a handler catches stop inside that handler, as their fiber ends in success.

## [02]-[FIBER_INSPECTION]

Stops inside a running fiber read its spans innermost first (`<name>:<status>`):

```js
(function chain(span) {
    return span ? [`${span.name}:${span.status?._tag}`, ...chain(span.parent?.value)] : [];
})(globalThis['~effect/Fiber/currentFiber'].context.mapUnsafe.get('effect/Tracer/ParentSpan')).join(' <- ');
```

- Fiber fields include `id`, `context`, `_parent`, `_children`, `_stack`, and `_exit`
- `Effect.fn('<name>')` spans name operations with `<anonymous>` JavaScript frames

## [03]-[FIBER_DIAGNOSTICS]

`FiberDiagnostics` is a `Supervisor` that records live fibers, what each waits on, and defects no fiber observed:
- `Effect.withSupervisor(main, diagnostics)` installs the value of `FiberDiagnostics.make()`
- `FiberDiagnostics.snapshot` lists each fiber as `Running`, `Pending`, or `Blocked` with `blockedOn`, and `stats` counts them
- `References.CurrentStackFrame` in `entry.fiber.context` names a fiber of `Effect.fn`
- `FiberDiagnostics.watch(diagnostics, { quietFor, onStall })` reports a stall, `Running` being CPU work and `Pending` a wait on the host
- `FiberDiagnostics.settle(diagnostics)` runs before a leak check, and `unjoinedDefects` holds the latest defects of fibers without a waiter

## [04]-[DEVTOOLS]

DevTools record a running program where a pause hides the fault. Use `typescript:effect` for `effect/devtools` setup and `typescript:ui` for `@effect/ui-devtools` authoring:
- `effect/devtools` streams fiber spans, metrics, and runtime dumps
- `effect-ui-devtools` holds `effect/ui` messages and model diffs, and steps through history
