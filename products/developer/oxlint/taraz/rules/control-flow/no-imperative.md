# [NO_IMPERATIVE]

`taraz/no-imperative` reports mutable bindings, loops, and statement branches, naming the expression member that replaces each.

## [01]-[REASON]

Statements change state step by step, and expressions state each value once. Each report names its replacement: `let` and `var` become `const` from one expression or a fold, loops become an `Array` or `Iterator` traversal, `Effect.forEach`, or a `Stream`, and `if` statements become a ternary, `Match`, a table read, or `Option` and `Result` combinators. Effect bodies choose between effects with a ternary, `Effect.when`, or `Effect.filterOrFail`, and a `forEach` callback filters its items first. Host procedures returning nothing (event listeners, disposers, rule visitors, `import.meta.main` blocks) keep one `if` with no `else` and no `return`, `throw`, `break`, `continue`, `await`, or `yield`. Synchronous Effect operations such as `Deferred.doneUnsafe` can run in these guards. A lone `if (...) throw` guard stays in modules importing nothing from Effect.

A counted loop may repeat a parameterless call to a supplied callback, synchronously or with a serial `await`. Both the count and the callback come from parameters. This keeps iterator allocations and extra promise scheduling out of measured work. Traversing data or accumulating results still calls for a combinator.

## [02]-[REFUSED]

```ts
let a = 1;
for (const b of c) d(b);
export const f = (x: number) => {
    if (x > 1) {
        return 1;
    }
    return 2;
};
```

## [03]-[ACCEPTED]

```ts
import { Array } from 'effect';

const a = 1;
Array.forEach(c, d);
export const f = (x: number) => (x > 1 ? 1 : 2);
element.addEventListener('keydown', ({ key }) => {
    if (key === 'Escape') {
        hide();
    }
});
```
