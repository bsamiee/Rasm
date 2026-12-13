# [NO_GROWING_ARRAY_IN_REDUCE]

`taraz/no-growing-array-in-reduce` reports an append that copies a reducer's accumulated array back into the same field.

## [01]-[REASON]

Appending each item copies every earlier append. Store the field as a `Chunk`, append each item, and convert once when the consumer needs an array.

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
