# [NO_INEFFECTIVE_RETRY_LIMIT]

`taraz/no-ineffective-retry-limit` reports retry policies whose written limits allow indefinite attempts and `Effect.retryOrElse` policies that never exhaust.

## [01]-[REASON]

`Schedule.recurs(Infinity)` allows unlimited recurrences. `Schedule.upTo` needs a finite attempt count or elapsed duration to stop its schedule. `Schedule.max` stops when any constituent schedule stops. `Schedule.min` continues while any constituent can recur, so a forever branch prevents retry exhaustion.

## [02]-[REFUSED]

```ts
import { Effect, Schedule } from 'effect';

Effect.retry(load, Schedule.recurs(Infinity));
Effect.retryOrElse(load, Schedule.min([Schedule.forever, Schedule.recurs(3)]), recover);
```

## [03]-[ACCEPTED]

```ts
import { Effect, Schedule } from 'effect';

Effect.retry(load, { times: 3 });
Effect.retryOrElse(load, Schedule.max([Schedule.spaced('1 second'), Schedule.recurs(3)]), recover);
Effect.retry(load, Schedule.spaced('1 second'));
```

The final example gives supervision responsibility for ending a recurring operation.
