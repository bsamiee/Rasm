# [NO_FOLD_OVER_RUN_COLLECT]

`taraz/no-fold-over-run-collect` reports a collected stream that is copied, or folded into one value.

## [01]-[REASON]

`Stream.runCollect` holds every element in memory, so folding its array (a length, a join) keeps the whole stream to compute one value, and spreading its result copies an array it already returned. `Stream.mkString`, `runCount`, `runHead`, `runLast`, and `runFold` compute the value as elements arrive.

## [02]-[REFUSED]

```ts
import { Array, Effect, Stream } from 'effect';

Effect.map(Stream.runCollect(s), (rows) => rows.length);
s.pipe(Stream.runCollect, Effect.map(Array.join('')));
```

## [03]-[ACCEPTED]

```ts
import { Effect, Stream } from 'effect';

Stream.runCount(s);
Stream.mkString(s);
Effect.map(Stream.runCollect(s), (rows) => rows.map(read));
```
