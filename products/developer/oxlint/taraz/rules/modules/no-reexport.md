# [NO_REEXPORT]

`taraz/no-reexport` reports a second path to a name declared in another module.

## [01]-[REASON]

Named, default, and wildcard re-exports make the same declaration reachable through several import paths. Readers import directly from the module that declares it.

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
