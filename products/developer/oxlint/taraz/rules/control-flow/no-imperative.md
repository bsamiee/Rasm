# [NO_IMPERATIVE]

`taraz/no-imperative` reports mutable bindings, loops, and statement branches, naming the expression member that replaces each.

## [01]-[REASON]

Expressions state each value once. Bind with `const`, pass accumulated state through a fold, traverse with `Array`, `Iterator`, `Effect.forEach`, or `Stream`, and choose values with a ternary, `Match`, a table, or the owning `Option` or `Result` combinator. Checks report switch statements returning one value per case and guards in proved array traversals. Filter before visiting only when later selection is independent of earlier writes. Host procedures returning nothing can use one `if` without an alternate or control transfer. Synchronous operations (`Deferred.doneUnsafe`) can run in these guards. Lone `if (...) throw` guards stay in modules importing nothing from Effect.

Counted loops can repeat a parameterless call to a supplied callback, synchronously or with a serial `await`. Both the count and the callback come from parameters. Counted loops avoid iterator allocations and extra promise scheduling in measured work. Traversing data or accumulating results requires a combinator.

Functions a compiler translates into another language keep their statements. TypeGPU turns a function opening with `'use gpu'` into a shader, where a ternary evaluates both branches and no closure exists to fold with. Surrounding and sibling functions report.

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

## [04]-[FIX]

`oxlint --fix` writes one ternary for branches that each return or `yield*` a single value, and `Effect.void` for a missing Effect branch. Comments between the branches stop the fix.

## [05]-[OPTIONS]

`directives` lists directives opening functions a compiler translates into another language, `['use gpu']` by default:

```json
{ "rules": { "taraz/no-imperative": ["error", { "directives": ["use gpu"] }] } }
```
