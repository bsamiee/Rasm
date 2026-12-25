# [NO_RESTATED_MATCH]

`taraz/no-restated-match` reports a match with an arm that returns its own case unchanged.

## [01]-[REASON]

`Option.flatMap` and `Result.getOrElse` name the decision and leave the unchanged case to the combinator. A match remains where each arm computes a value. `effecttsgo/option-match-to-combinator` and `effecttsgo/option-match-boolean-to-predicate` report the `Option` matches that unwrap or fold to a boolean.

## [02]-[REFUSED]

```ts
import { Function, Option, Result } from 'effect';

const owner = Option.match(id, { onNone: Option.none, onSome: findOwner });
const label = Result.match(name, { onFailure: () => 'unnamed', onSuccess: Function.identity });
```

## [03]-[ACCEPTED]

```ts
import { Option, Result } from 'effect';

const owner = Option.flatMap(id, findOwner);
const label = Result.getOrElse(name, () => 'unnamed');
```

## [04]-[FIX]

`oxlint --fix` writes the combinator.
