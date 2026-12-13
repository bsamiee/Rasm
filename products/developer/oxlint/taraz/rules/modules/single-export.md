# [SINGLE_EXPORT]

`taraz/single-export` reports public names that belong to separate module concepts.

## [01]-[REASON]

One concept owns the work behind an import path. A type and its companion value share a name. Types the public declaration uses remain part of that contract, including types needed for declaration emit. When a service owns its constructor, a caller can supply its dependencies and choose its lifetime.

## [02]-[REFUSED]

```ts
import { Context, Layer } from 'effect';

export const Ledger = Context.Service<{ readonly balance: number }>('Ledger');
export const ledgerLayer = (balance: number) => Layer.succeed(Ledger, { balance });
```

## [03]-[ACCEPTED]

```ts
import { Context, Effect } from 'effect';

export class Ledger extends Context.Service<Ledger>()('Ledger', {
    make: (balance: number) => Effect.succeed({ balance }),
}) {}
```
