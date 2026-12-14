# [PREFER_TAGGED_HANDLER]

`taraz/prefer-tagged-handler` selects typed failures by tag or nested reason.

## [01]-[REASON]

`Effect.catchTag` removes the handled case from the failure channel. Use `Effect.catchReason` for a reason inside an outer error. Keep a separate fallback when the original handler recovered from other errors too. A compound predicate can carry an additional condition that the tag alone cannot express.

Use `Effect.catchTag(['Busy', 'Unavailable'], retry)` when either tag selects the same handler. Preserve predicates that also check a field or compare another binding.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

task.pipe(Effect.catch((error) => error._tag === 'Busy' ? retry(error) : Effect.fail(error)));
task.pipe(Effect.catchIf((error) => error.reason._tag === 'Expired', renew));
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

task.pipe(Effect.catchTag('Busy', retry));
task.pipe(Effect.catchReason('SessionError', 'Expired', (_, error) => renew(error)));
```

## [04]-[FIX]

`oxlint --fix` writes `Effect.catchTag` for a ternary that handles one tag and fails with every other error.
