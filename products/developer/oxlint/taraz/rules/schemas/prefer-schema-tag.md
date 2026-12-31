# [PREFER_SCHEMA_TAG]

`taraz/prefer-schema-tag` reports a literal paired with the same constant constructor default.

## [01]-[REASON]

`Schema.tag` derives the constructor default from the literal. Decoding defaults control how the schema handles a missing input key.

## [02]-[REFUSED]

```ts
import { Effect, Schema } from 'effect';

const version = Schema.Literal(1).pipe(Schema.withConstructorDefault(Effect.succeed(1 as const)));
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

const version = Schema.tag(1);
```

## [04]-[FIX]

`oxlint --fix` writes `Schema.tag` and keeps any decoding default on the resulting schema.
