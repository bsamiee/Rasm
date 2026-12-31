# [NO_HIDDEN_SCHEMA_CLASS]

`taraz/no-hidden-schema-class` reports a private schema class an exported class holds as a static.

## [01]-[REASON]

Consumers read the class as `Store.Names` and have no name to import. Declaration files built from it repeat the constructor type with every inherited member. Unique symbol brands fail declaration emit with TS2527, and error classes fail with TS4023.

Exported classes appear in declaration files as `typeof Names`, and schema values as their own `Schema.Struct` type.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

class Names extends Schema.Opaque<Names>()(Schema.Struct({ publisher: Schema.String })) {}

class Store extends Schema.Class<Store>('Store')({ id: Schema.String }) {
    static readonly Names = Names;
}

export { Store };
```

## [03]-[ACCEPTED]

Export a class with members, a brand, or a type callers name.

```ts
import { Schema } from 'effect';

class Names extends Schema.Opaque<Names>()(Schema.Struct({ publisher: Schema.String })) {}

class Store extends Schema.Class<Store>('Store')({ id: Schema.String }) {}

export { Names, Store };
```

Declare any other shape as a value; read its type as `typeof Store.Names.Type`.

```ts
import { Schema } from 'effect';

class Store extends Schema.Class<Store>('Store')({ id: Schema.String }) {
    static readonly Names = Schema.Struct({ publisher: Schema.String });
}

export { Store };
```
