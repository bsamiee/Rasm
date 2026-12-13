# [PREFER_SCHEMA_OPAQUE]

`taraz/prefer-schema-opaque` reports a schema whose type is spelled apart from it.

## [01]-[REASON]

`type Row = typeof Row.Type` beside a struct schema gives one concept 2 declarations, and hovers and errors print the expanded structure. `Schema.Opaque` declares one class that is both the schema and its nominal type. Branded schemas stay, as the brand already names the type.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

const Row = Schema.Struct({ id: Schema.String });
type Row = typeof Row.Type;
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

class Row extends Schema.Opaque<Row>()(Schema.Struct({ id: Schema.String })) {}
```
