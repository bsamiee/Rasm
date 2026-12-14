# [NO_FUNCTION_SCOPED_CONSTANT]

`taraz/no-function-scoped-constant` reports a schema, query, matcher, or pattern built inside a function though it reads nothing from that function.

## [01]-[REASON]

Bind reusable values at module scope or once during layer and service construction. Schema transformations read their input schema when applied. A transform stays inside its function when the input schema or a preceding pipeline step depends on local values.

Reuse a `RegExp` constructed from named constants when every use is `test` or `exec`. Global and sticky patterns advance `lastIndex`. Patterns passed to other callers can change.

Effect compiles a schema once and keeps the parser with it, so `Schema.is` and `Schema.decodeUnknownSync` over a bound schema cost nothing per call and stay where they read best. Building a schema allocates a new one to compile. Modules importing a test runner build each value a handful of times and stay unreported.

## [02]-[REFUSED]

```ts
import { Schema } from 'effect';

const read = (raw: unknown) => {
    const Page = Schema.Struct({ rows: Schema.Array(Schema.String) });
    return Schema.decodeUnknownSync(Page)(raw);
};
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';

const Page = Schema.Struct({ rows: Schema.Array(Schema.String) });
const read = (raw: unknown) => Schema.decodeUnknownSync(Page)(raw);
```

## [04]-[FIX]

`oxlint --fix` moves a value bound to its own `const` above the enclosing statement when its name is free in the module and every binding it reads is declared earlier. A value built inline needs a name only its author can choose.
