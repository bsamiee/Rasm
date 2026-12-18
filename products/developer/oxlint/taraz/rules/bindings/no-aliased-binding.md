# [NO_ALIASED_BINDING]

`taraz/no-aliased-binding` reports a second name bound to an import, export, destructured key, type, or constant.

## [01]-[REASON]

Aliases hide readers from searches and renames. When an import name collides with a declaration local to the module, give that declaration its own name. Reserved words, keys without valid binding names, keys dropped before a rest element, and externally owned names can require a rename. A local snapshot of a live import keeps the value it had when taken.

Use primitive types, qualified references, and type imports directly. A generic rename passes the same unconstrained parameters in the same order. Local copies of Effect members use the original module where every reader can see it.

## [02]-[REFUSED]

```ts
import { a as b } from 'x';
import { Effect } from 'effect';
const { left: first } = pair;
const c = b;
const transform = Effect.map;
transform(work, f);
export { c as d };
```

## [03]-[ACCEPTED]

```ts
import { a } from 'x';
import { Effect } from 'effect';
const { left } = pair;
Effect.map(work, f);
export { a, left };
```

## [04]-[FIX]

`oxlint --fix` removes the second name and writes the first at every read. Exported names, generic type aliases, names colliding with a local declaration, and a rename of a key or import that an earlier binding in the same scope also renames stay for a manual rename.
