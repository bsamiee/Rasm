# [NO_REDUNDANT_SCHEMA_TYPE]

`taraz/no-redundant-schema-type` reports a one-reader alias for a decoded schema type and an empty opaque class that only forwards a struct to its owner.

## [01]-[REASON]

Read the decoded type from its schema or its derived case or field. Public contracts, heritage clauses, and readers where another binding shadows the schema retain the type declaration. A class merge preserves construction order and bindings, and keeps recursive, branded, and behavioral classes.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

class Names extends Schema.Opaque<Names>()(Schema.Struct({ publisher: Schema.String })) {}

export class Store {
    static readonly Names = Names;
}
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

export class Store {
    static readonly Names = Schema.Struct({ publisher: Schema.String });
}
```

Consumers use `typeof Store.Names.Type` for decoded inputs.

## [04]-[FIX]

`oxlint --fix` writes `typeof` at the only reader of the alias and removes the alias.
