# [NO_ALIASED_BINDING]

`taraz/no-aliased-binding` reports a second name bound to an import, export, destructured key, type, or constant.

## [01]-[REASON]

A second name splits one value across 2 spellings, so a search for the declared name misses every read through the alias, and a rename reaches only one of them. Renames that resolve a collision stay: a reserved word, a quoted key, a key dropped before a rest element, and one name imported from 2 modules.

## [02]-[REFUSED]

```ts
import { a as b } from 'x';
const { left: first } = pair;
const c = b;
export { c as d };
```

## [03]-[ACCEPTED]

```ts
import { a } from 'x';
const { left } = pair;
export { a, left };
```
