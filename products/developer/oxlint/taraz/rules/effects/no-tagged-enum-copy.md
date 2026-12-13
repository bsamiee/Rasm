# [NO_TAGGED_ENUM_COPY]

`taraz/no-tagged-enum-copy` reports attempts to copy or extend the constructors returned by `Data.taggedEnum`.

## [01]-[REASON]

The proxy creates each constructor on a named read. Spreads, rest bindings and enumeration see no cases. Assigning a helper to the proxy makes a later read of that name return a case constructor.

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
