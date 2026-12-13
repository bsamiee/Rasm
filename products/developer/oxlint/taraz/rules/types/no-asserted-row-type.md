# [NO_ASSERTED_ROW_TYPE]

`taraz/no-asserted-row-type` reports SQL row types asserted with a type argument.

## [01]-[REASON]

Effect SQL's row type arguments assert column types without checking them. The rule recognizes SQL clients from their service, typed input, or driver. `SqlSchema.findAll`, `findOne`, `findOneOption`, and `findNonEmpty` decode each row through a schema.

## [02]-[REFUSED]

```ts
import { SqlClient } from 'effect/sql';

SqlClient.SqlClient.use((sql) => sql<{ readonly id: number }>`select id from items`);
```

## [03]-[ACCEPTED]

```ts
import { Schema } from 'effect';
import { SqlClient, SqlSchema } from 'effect/sql';

const items = SqlSchema.findAll({
    Request: Schema.Void,
    Result: Schema.Struct({ id: Schema.Number }),
    execute: () => SqlClient.SqlClient.use((sql) => sql`select id from items`),
});
```
