# [NO_REEXPORT]

`taraz/no-reexport` reports a second path to a name declared in another module.

## [01]-[REASON]

Named and wildcard re-export statements make the same declaration reachable through several import paths. Readers import directly from the module that declares it. A host can still consume its default export expression, such as a shared test configuration. Cloudflare loads an Effect cluster through the worker entry point, which exports the four Durable Object classes under their original names alongside the default handler.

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
