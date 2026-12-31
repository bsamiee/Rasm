# [NO_ASSERTED_ROW_TYPE]

`taraz/no-asserted-row-type` reports SQL row types asserted with a type argument on a call.

## [01]-[REASON]

Effect SQL's row type arguments assert column types without checking them. Analysis recognizes SQL clients from their service, typed input, or driver, and checks `unsafe`, `Statement.statement`, and template calls given their strings. `SqlSchema.findAll`, `findOne`, `findOneOption`, and `findNonEmpty` decode each row through a schema. `effecttsgo/sql-tagged-row-type-to-sql-schema` reports the tagged template form.

## [02]-[REFUSED]

```ts
import { SqlClient } from 'effect/sql';

SqlClient.SqlClient.use((sql) => sql.unsafe<{ readonly id: number }>('select id from items'));
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';
import { SqlClient, SqlSchema } from 'effect/sql';

const items = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ id: Schema.Number }),
    execute: () => SqlClient.SqlClient.use((sql) => sql.unsafe('select id from items')),
});
```
