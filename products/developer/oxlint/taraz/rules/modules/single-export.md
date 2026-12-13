# [SINGLE_EXPORT]

`taraz/single-export` reports a second runtime name in a module.

## [01]-[REASON]

One operation owns the work behind an import path. When a service owns its constructor, a caller can supply its dependencies and choose its lifetime. Overloads and a companion type share one name.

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
