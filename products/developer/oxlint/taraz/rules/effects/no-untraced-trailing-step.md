# [NO_UNTRACED_TRAILING_STEP]

`taraz/no-untraced-trailing-step` reports a trailing `Effect.fn` step that returns no effect.

## [01]-[REASON]

`Effect.fn(name)(body, ...steps)` runs each step inside its span. Trailing steps returning a `Stream` or another non-effect value (`Stream.unwrap`) leave nothing to trace and drop the span. `flow(Effect.fn(name)(body), step)` applies the step after the traced effect.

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
