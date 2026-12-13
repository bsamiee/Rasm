# [NO_ALIASED_BINDING]

`taraz/no-aliased-binding` reports a second name bound to an import, export, destructured key, type, or constant.

## [01]-[REASON]

Aliases hide readers from searches and renames. Keep renames for reserved words, keys without valid binding names, keys dropped before a rest element, and names shadowed at a reader. A local snapshot of an imported binding keeps the value it had when the snapshot was taken.

Local copies of imported Effect members can use their module name where every reader can see that import.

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
