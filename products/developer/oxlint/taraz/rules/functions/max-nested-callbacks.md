# [MAX_NESTED_CALLBACKS]

`taraz/max-nested-callbacks` bounds callback nesting depth.

## [01]-[REASON]

Each nested callback adds a scope and an indentation level, and deep nesting hides the order of steps. A pipeline or generator states the same steps one after another. Suite callbacks (`describe`, `suite`) and expression-bodied callbacks holding no branch add no level.

## [02]-[REFUSED]

```ts
a(() => {
    b(() => {
        c(() => {
            d(() => {
                e();
            });
        });
    });
});
```

## [03]-[ACCEPTED]

```ts
import { Effect } from 'effect';

Effect.gen(function* () {
    yield* a;
    yield* b;
    yield* c;
    yield* d;
});
```

## [04]-[OPTIONS]

One integer, the deepest nesting allowed, at least 1 and 3 by default:

```json
{ "rules": { "taraz/max-nested-callbacks": ["error", 4] } }
```
