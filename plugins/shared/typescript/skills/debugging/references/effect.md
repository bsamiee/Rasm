# [EFFECT]

Programs on Effect 4, whose failures are values and whose frames run inside the fiber loop.

## [01]-[STOPS]

- Breakpoints on lines of `Effect.gen`, `Effect.fn`, and `Effect.fnUntraced` generators bind and show locals as in plain functions
- Constructing an effect runs nothing, so a breakpoint goes on a line inside the generator, service method, or callback that executes
- Frames below a generator include `FiberImpl.runLoop`. Read spans for the call path after a fiber resumes from sleep
- `exceptions` stop on no failure, as a failed effect throws nothing, so a breakpoint goes where the error is built or where its cause is read

## [02]-[FIBER]

Expressions evaluated at a stop inside a fiber read its id, then its spans innermost first as `<name>:<status>`:

```js
globalThis['~effect/Fiber/currentFiber'].id
(() => { const spans = []; for (let span = globalThis['~effect/Fiber/currentFiber'].context.mapUnsafe.get('effect/Tracer/ParentSpan'); span && spans.length < 10; span = span.parent && (span.parent.value ?? (span.parent._tag === 'None' ? undefined : span.parent))) spans.push(`${span.name}:${span.status?._tag}`); return spans.join(' <- '); })()
```

- Fiber fields: `id`, `context`, `cache`, `_parent`, `_children`, `_stack`, `_exit`
- Spans of `Effect.fn('<name>')` name an operation whose frame reads `<anonymous>`

## [03]-[DEFECTS]

One conditional breakpoint stops each fiber that ends in a defect, through the sources and maps the package publishes:
1. `realpath node_modules/effect` prints `<package>`, and `rg -n 'this._exit = exit' <package>/src/internal/effect.ts` prints the line
2. Add a launch breakpoint with these fields

   ```json
   {
     "file": "<package>/src/internal/effect.ts",
     "statement": "this._exit = exit",
     "condition": "exit._tag === 'Failure' && exit.cause.reasons.some((reason) => reason._tag === 'Die')"
   }
   ```

3. Pass this expression to `evaluate`

   ```js
   ({
     fiber: this.id,
     reasons: exit.cause.reasons.map((reason) => reason._tag),
     defect: String(exit.cause.reasons.find((reason) => reason._tag === 'Die')?.defect),
   })
   ```

- `exit._tag === 'Failure'` alone stops failures and interruptions too, as `exit.cause.reasons` holds `Fail`, `Die`, and `Interrupt` cases
- Defects caught before their fiber ends never reach this line, so the breakpoint goes in the handler that catches them
