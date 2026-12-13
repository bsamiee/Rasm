# [NO_REDUNDANT_SCHEMA_TYPE]

`taraz/no-redundant-schema-type` reports a type alias repeating a struct's decoded type and an empty class that only forwards a struct to its owner.

## [01]-[REASON]

The schema already names its decoded type. A second declaration can hide the fields a reader needs. A recursive schema, a class with behavior, and a schema read by the owner's base class each need their own binding.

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
