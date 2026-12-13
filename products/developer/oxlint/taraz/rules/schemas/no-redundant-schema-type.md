# [NO_REDUNDANT_SCHEMA_TYPE]

`taraz/no-redundant-schema-type` reports a private alias used at most once for a struct's decoded type and an empty class that only forwards a struct to its owner.

## [01]-[REASON]

Read the decoded type from its schema at the point of use. Public type contracts and repeated local type references can use a name. A recursive schema, a branded class, a class with behavior, and a schema read by the owner's base class retain their declarations.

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

A consumer names the decoded input with `typeof Store.Names.Type`.
