# [NO_GROWING_ARRAY_IN_REDUCE]

`taraz/no-growing-array-in-reduce` reports repeated copies of a growing accumulator array, including concatenation through an array or struct reducer.

## [01]-[REASON]

Extending an array by spreading copies every earlier item. Store the accumulator as a `Chunk`, extend it in the same order, and convert once when the consumer needs an array.

Array concatenation reducers call `concat` at each step, including inside `Struct.makeReducer`. Flatten those batches in one pass.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

Effect.reduce(items, () => ({ found: [] }), ({ found }, item) =>
    Effect.map(read(item), (value) => ({ found: [...found, value] })),
);
```

## [03]-[ACCEPTED]

```ts
import { Chunk, Effect } from 'effect';

Effect.reduce(items, () => ({ found: Chunk.empty<Value>() }), ({ found }, item) =>
    Effect.map(read(item), (value) => ({ found: Chunk.append(found, value) })),
);
```
