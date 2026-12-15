# [PREFER_TAGGED_UNION]

`taraz/prefer-tagged-union` reports a union of tagged cases written by hand where an Effect owner declares it.

## [01]-[REASON]

`Data.TaggedEnum` derives a readonly union for internal values without a runtime codec. `Schema.TaggedUnion` builds the tagged structs, constructors, and guards together when a codec is needed. Keep `Schema.Union` for nested unions, custom discriminants, member transforms, shared variants, and explicit matching modes.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

const State = Schema.Union([Schema.TaggedStruct('Idle', {}), Schema.TaggedStruct('Busy', { id: Schema.String })]);
type Event = { readonly _tag: 'Sent' } | { readonly _tag: 'Failed'; readonly reason: string };
```

## [03]-[ACCEPTED]

```ts
import { Data, Schema } from 'effect';

const State = Schema.TaggedUnion({ Idle: {}, Busy: { id: Schema.String } });
type Event = Data.TaggedEnum<{ Sent: {}; Failed: { readonly reason: string } }>;
```

## [04]-[FIX]

`oxlint --fix` writes `Schema.TaggedUnion` for a union of tagged structs.
