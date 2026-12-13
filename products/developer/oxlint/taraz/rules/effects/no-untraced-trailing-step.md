# [NO_UNTRACED_TRAILING_STEP]

`taraz/no-untraced-trailing-step` reports a trailing `Effect.fn` step that returns no effect.

## [01]-[REASON]

`Effect.fn(name)(body, ...steps)` runs each step inside its span, so a trailing step returning a `Stream` or another value that is no effect (`Stream.unwrap`) leaves nothing to trace and drops the span. `flow(Effect.fn(name)(body), step)` applies the step after the traced effect.

## [02]-[REFUSED]

```ts
import { Effect, Stream } from 'effect';

Effect.fn('read')(function* () {}, Stream.unwrap);
```

## [03]-[ACCEPTED]

```ts
import { Effect, flow, Stream } from 'effect';

flow(Effect.fn('read')(function* () {}), Stream.unwrap);
Effect.fn('write')(function* () {}, Effect.scoped);
```
