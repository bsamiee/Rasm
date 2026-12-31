# [NO_FOLD_OVER_RUN_COLLECT]

`taraz/no-fold-over-run-collect` reports collection without a terminating step, folds over collected arrays, and immediate array copies.

## [01]-[REASON]

`Stream.runCollect` holds every element in memory. Folding its array (a length, a join) keeps the whole stream to compute one value, and spreading its result copies the returned array. `Stream.mkString`, `runCount`, `runHead`, `runLast`, and `runFold` compute the value as elements arrive.

Use `Stream.runFold` when the result depends on reaching the end of the stream. `Stream.runHead` stops after the first element and changes which upstream effects run and which failures callers observe.

Limit continuous streams before collecting them. Finite `Stream.take` calls cap stored elements. Event subscriptions can finish after one event with `{ once: true }`. Closing a queue lets a queue-backed stream finish. `Stream.timeout` ends a stream after inactivity. `Effect.timeout` supplies an elapsed-time limit when the collecting fiber can be interrupted, and `Effect.race` requires a successful peer to interrupt the collection.

`Schedule.spaced`, `fixed`, `windowed`, `exponential`, and `fibonacci` control the delay between events. Each keeps scheduling events until some other operation stops it.

## [02]-[REFUSED]

```ts
import { Array, Effect, Stream } from 'effect';

Effect.map(Stream.runCollect(s), (rows) => rows.length);
s.pipe(Stream.runCollect, Effect.map(Array.join('')));
Stream.tick('1 second').pipe(Stream.take(Infinity), Stream.runCollect);
```

## [03]-[ACCEPTED]

```ts
import { Effect, Stream } from 'effect';

Stream.runCount(s);
Stream.mkString(s);
Effect.map(Stream.runCollect(s), (rows) => rows.map(read));
Stream.tick('1 second').pipe(Stream.take(10), Stream.runCollect);
```

## [04]-[FIX]

`oxlint --fix` writes `Stream.runCount`, `runHead`, or `runLast` for a length, first, or last read, and removes a copy of the collected array.
