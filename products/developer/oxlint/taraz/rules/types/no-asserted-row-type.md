# [NO_ASSERTED_ROW_TYPE]

`taraz/no-asserted-row-type` reports SQL row types asserted with a type argument.

## [01]-[REASON]

`sql.unsafe<Row>(...)` states a row type no code checks against the query, so a changed column compiles and fails at run time. `SqlSchema.findAll`, `findOne`, `findOneOption`, and `findNonEmpty` decode each row through a schema.

## [02]-[REFUSED]

```ts
sql.unsafe<{ readonly id: number }>('select id from items');
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';
import { SqlSchema } from 'effect/sql';

const items = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ id: Schema.Number }),
    execute: () => sql`select id from items`,
});
```
