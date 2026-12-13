# [NO_TAGGED_ENUM_COPY]

`taraz/no-tagged-enum-copy` reports attempts to copy or extend the constructors returned by `Data.taggedEnum`.

## [01]-[REASON]

Proxy reads create each constructor by name. Spreads, rest bindings, and enumeration see no cases. Assigning a helper to the proxy makes a later read of its name return a case constructor.

## [02]-[REFUSED]

```ts
import { Data } from 'effect';

const cases = Data.taggedEnum<State>();
const copy = { ...cases };
```

## [03]-[ACCEPTED]

```ts
import { Data } from 'effect';

const { Open, Closed } = Data.taggedEnum<State>();
```
