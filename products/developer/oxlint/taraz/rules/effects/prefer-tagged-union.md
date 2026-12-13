# [PREFER_TAGGED_UNION]

`taraz/prefer-tagged-union` uses a local Effect union to construct and identify its cases.

## [01]-[REASON]

Type annotations tie a value to `Schema.TaggedUnion` or a type to its `Data.taggedEnum` constructors. The rule requires that the same owner is visible at the use. Raw protocol data and structural patterns passed to `Match.when` can contain a literal `_tag`.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

const State = Schema.TaggedUnion({ Idle: {}, Busy: { id: Schema.String } });
const start: typeof State.Type = { _tag: 'Idle' };
const idle = (s: typeof State.Type) => s._tag === 'Idle';
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

const State = Schema.TaggedUnion({ Idle: {}, Busy: { id: Schema.String } });
const start = State.cases.Idle.make({});
State.guards.Idle(start);
```
