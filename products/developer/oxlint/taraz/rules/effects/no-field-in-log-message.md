# [NO_FIELD_IN_LOG_MESSAGE]

`taraz/no-field-in-log-message` reports structured data passed inside a log message.

## [01]-[REASON]

Log messages render embedded records as text and prevent field filters and aggregation. Attach fields with `Effect.annotateLogs` and keep the message as text or a `Cause`.

Indexed traversals pass extra arguments to a variadic logger. Use `(line) => Console.log(line)` to print only the item. Reducers supply their accumulator. When a failure handler logs a typed error, `Cause.fail(error)` preserves it as a cause. Cause handlers receive the cause directly.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.logInfo('started', { port });
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.logInfo('started').pipe(Effect.annotateLogs({ port }));
Effect.logError('failed', cause);
```

## [04]-[FIX]

Editors suggest a unary callback for an indexed traversal and `Cause.fail(error)` for a typed failure.
