# [PREFER_EFFECT_FN]

`taraz/prefer-effect-fn` reports a function returning a generator with a named outer span.

## [01]-[REASON]

`Effect.fn` connects the definition and call site to the span. Leave transforms inside the span in their original order. Move per-call attributes to the start of the generator when the values are stable. Keep explicit spans for dynamic names, custom parents and spans that cover only part of the operation.

## [02]-[REFUSED]

```ts
import { Effect } from 'effect';

const read = (id: string) => Effect.gen(function* () {
    return yield* lookup(id);
}).pipe(Effect.scoped, Effect.withSpan('read', { attributes: { id } }));
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

const read = Effect.fn('read')(function* (id: string) {
    yield* Effect.annotateCurrentSpan('id', id);
    return yield* lookup(id);
}, Effect.scoped);
```

## [04]-[FIX]

`oxlint --fix` rewrites arrow functions without a return type whose span options and later steps read none of their parameters.
