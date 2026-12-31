# [NO_ALIASED_BINDING]

`taraz/no-aliased-binding` reports a second name bound to an import, export, destructured key, type, or constant.

## [01]-[REASON]

Aliases hide references from searches and renames. When an import name collides with a declaration local to the module, give that declaration its own name. Reserved words, keys without valid binding names, keys dropped before a rest element, and externally owned names can require a rename. Local snapshots of live imports keep their value from the binding site.

Use primitive types, qualified references, and type imports directly. Generic renames pass the same unconstrained parameters in the same order. Reference Effect members directly through their module instead of binding local copies.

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

`oxlint --fix` removes the second name and writes the first at every read. Exported names, generic type aliases, names colliding with local declarations, and keys or imports renamed earlier in the same scope stay for manual changes.
