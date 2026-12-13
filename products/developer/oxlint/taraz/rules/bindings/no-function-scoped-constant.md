# [NO_FUNCTION_SCOPED_CONSTANT]

`taraz/no-function-scoped-constant` reports a schema, decoder, query, matcher, or pattern built inside a function though it reads nothing from that function.

## [01]-[REASON]

Bind reusable values at module scope or once during layer and service construction. Schema transformations read their input schema when applied. A transform stays inside its function when the input schema or a preceding pipeline step depends on local values.

Reuse a `RegExp` constructed from named constants when every use is `test` or `exec`. Global and sticky patterns advance `lastIndex`. Patterns passed to other callers can change.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

const read = (raw: unknown) => {
    const decode = Schema.decodeUnknownSync(Schema.Struct({ rows: Schema.Array(Schema.String) }));
    return decode(raw);
};
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

const decode = Schema.decodeUnknownSync(Schema.Struct({ rows: Schema.Array(Schema.String) }));
const read = (raw: unknown) => decode(raw);
```
