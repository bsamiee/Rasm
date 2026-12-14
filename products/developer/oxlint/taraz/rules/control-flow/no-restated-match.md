# [NO_RESTATED_MATCH]

`taraz/no-restated-match` reports a match with an arm that returns its own case unchanged.

## [01]-[REASON]

`Option.flatMap`, `Option.exists`, `Option.getOrElse`, and `Result.getOrElse` name the decision and leave the unchanged case to the combinator. A match remains where each arm computes a value.

## [02]-[REFUSED]

```ts
import { Option } from 'effect';

const owner = Option.match(id, { onNone: Option.none, onSome: findOwner });
const isLarge = Option.match(size, { onNone: () => false, onSome: (held) => held > 10 });
const label = Option.match(name, { onNone: () => 'unnamed', onSome: (held) => held });
```

## [03]-[ACCEPTED]

```ts
import { Option } from 'effect';

const owner = Option.flatMap(id, findOwner);
const isLarge = Option.exists(size, (held) => held > 10);
const label = Option.getOrElse(name, () => 'unnamed');
```

## [04]-[FIX]

`oxlint --fix` writes the combinator. `Option.exists` is reported where the other arm is written as a comparison, negation, or boolean literal.
