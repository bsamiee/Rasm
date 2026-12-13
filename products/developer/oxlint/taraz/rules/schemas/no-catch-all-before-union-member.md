# [NO_CATCH_ALL_BEFORE_UNION_MEMBER]

`taraz/no-catch-all-before-union-member` reports a schema that accepts every value listed before other union members.

## [01]-[REASON]

`Schema.Union` decodes with the first member that accepts the input, so `Schema.Unknown` or `Schema.Any` before other members decodes everything and the later members never run.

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
