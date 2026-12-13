# [NO_REEXPORT]

`taraz/no-reexport` reports a named second path to a name declared in another module.

## [01]-[REASON]

`export { a }` of an imported `a` and `export { b } from 'y'` give one declaration 2 import paths, so readers and refactors split across them and bundlers load the forwarding module for nothing. Readers import from the declaring module.

## [02]-[REFUSED]

```ts
import { a } from 'x';

export { a };
export { b } from 'y';
```

## [03]-[ACCEPTED]

```ts
import { a } from 'x';

const b = a();
export { b };
```
