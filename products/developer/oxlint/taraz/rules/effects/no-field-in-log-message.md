# [NO_FIELD_IN_LOG_MESSAGE]

`taraz/no-field-in-log-message` reports structured data passed inside a log message.

## [01]-[REASON]

A record inside the message renders as text, so log backends cannot filter or aggregate its fields. `Effect.annotateLogs` attaches the fields as annotations, and the message holds text or a `Cause`.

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
