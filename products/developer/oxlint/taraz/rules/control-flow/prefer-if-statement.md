# [PREFER_IF_STATEMENT]

`taraz/prefer-if-statement` reports a discarded match or map that runs a side effect in one arm and does nothing in the other.

## [01]-[REASON]

`Option.map(x, act)` and `Option.match` with an empty arm read as computing a value while they only run `act`. Effect code chooses between the effect and `Effect.void` with `Option.match` or a ternary, and a host callback returning nothing tests the value in one `if` with no `else`. A match whose result is used still computes a value when one arm returns `undefined`.

## [02]-[REFUSED]

```ts
import { Function, Option } from 'effect';

Option.map(x, act);
Option.match(x, { onNone: () => undefined, onSome: act });
(test ? Function.constVoid : () => act())();
```

## [03]-[ACCEPTED]

```ts
import { Effect, Option } from 'effect';

Option.match(x, { onNone: () => Effect.void, onSome: act });
const run = (value: string | undefined): void => {
    if (value !== undefined) {
        act(value);
    }
};
```
