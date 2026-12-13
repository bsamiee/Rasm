# [NO_REEXPORT]

`taraz/no-reexport` reports a second path to a name declared in another module.

## [01]-[REASON]

Readers import directly from the module declaring a name. Copying an imported name through a local binding or destructuring a module namespace still adds an import path. A default export expression can supply a host with its one value, such as a shared test configuration. Cloudflare loads the four Effect cluster Durable Object classes under their original names alongside the worker's default handler.

## [02]-[REFUSED]

```ts
import { a } from 'x';
import * as protocol from 'protocol';

export { a };
export { b } from 'y';
export const { read } = protocol;
```

## [03]-[ACCEPTED]

```ts
import { a } from 'x';

const b = a();
export { b };
```
