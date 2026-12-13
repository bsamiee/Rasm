# [SINGLE_EXPORT]

`taraz/single-export` reports unrelated exports in one module.

## [01]-[REASON]

Each module has an import path for its concept. A type and a value with the same name count as one export. A service can export its layers beside its key, so a bundler can drop a layer when a caller imports only the key.

## [02]-[REFUSED]

```ts
import { Context, Layer } from 'effect';

export const Ledger = Context.Service<{ readonly balance: number }>('Ledger');
const Clock = Context.Service<{ readonly now: () => number }>('Clock');
export const clockLayer = Layer.succeed(Clock, { now: Date.now });
```

## [03]-[ACCEPTED]

```ts
import { Context, Layer } from 'effect';

export const Ledger = Context.Service<{ readonly balance: number }>('Ledger');
export const ledgerLayer = (balance: number) => Layer.succeed(Ledger, { balance });
```
