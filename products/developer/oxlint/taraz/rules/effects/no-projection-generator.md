# [NO_PROJECTION_GENERATOR]

`taraz/no-projection-generator` reports two-statement generators that yield an existing Effect and project its result.

## [01]-[REASON]

Use `Effect.map` for the projection. Keep generators that defer construction or sequence effects.

## [02]-[REFUSED]

```ts
const load = Effect.sync(read);
Effect.gen(function* () {
    const entry = yield* load;
    return entry.count;
});
```

## [03]-[ACCEPTED]

```ts
const load = Effect.sync(read);
Effect.map(load, (entry) => entry.count);
```

## [04]-[FIX]

`oxlint --fix` writes `Effect.map` with the generator's binding and result, or the Effect itself when it returns the result unchanged.
