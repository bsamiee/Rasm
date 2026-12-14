# [NO_CATCH_ALL_BEFORE_UNION_MEMBER]

`taraz/no-catch-all-before-union-member` reports a schema that accepts every value listed before other union members.

## [01]-[REASON]

With default `anyOf` matching, `Schema.Unknown`, `Schema.Any`, and `Schema.Void` accept every present input and prevent later members from decoding it. `oneOf` requires exactly one match, so its member order does not have this effect.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

Schema.Union([Schema.Unknown, Schema.String]);
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

Schema.Union([Schema.String, Schema.Unknown]);
```

## [04]-[FIX]

Editors suggest moving the catch-all schema behind the last reachable member.
