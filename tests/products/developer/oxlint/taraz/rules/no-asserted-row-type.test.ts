import { testRule } from '#/test-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

testRule('no-asserted-row-type', {
    valid: [
        {
            name: 'allows untyped sql.unsafe and default open row types object, SqlConnection.Row, and index signature',
            code: `import type { SqlClient, SqlConnection } from 'effect/sql'; const a = (sql: SqlClient.SqlClient) => sql.unsafe('select 1'); const b = (sql: SqlClient.SqlClient) => sql.unsafe<object>('select 1'); const c = (sql: SqlClient.SqlClient) => sql.unsafe<SqlConnection.Row>('select 1'); const d = (sql: SqlClient.SqlClient) => sql.unsafe<{ readonly [column: string]: unknown }>('select 1');`,
        },
        {
            name: 'allows non-effect/sql imports, Effect.unsafe, shadowed sql parameters, and non-client receivers',
            code: `import { Effect } from 'effect'; import { SqlClient } from 'effect/sql'; import type { SqlClient as OtherClient } from 'other'; const a = (sql: OtherClient.SqlClient) => sql.unsafe<{ a: number }>('select 1'); Effect.unsafe<{ a: number }>('select 1'); const b = (sql: SqlClient.SqlClient) => ((sql) => sql.unsafe<{ a: number }>('select 1'))(other); SqlClient.SqlClient.use((service) => other.unsafe<{ a: number }>('select 1'));`,
        },
        {
            name: 'allows reassigned service parameters, union-typed receivers, non-effect Statement, and tagged template syntax',
            code: `import { SqlClient } from 'effect/sql'; import { Statement } from 'other'; SqlClient.SqlClient.use((service) => { service = substitute; return service.unsafe<{ a: number }>('select 1'); }); Statement.statement<{ a: number }>(acquire, compiler, strings, params, attributes, undefined); const union = (sql: SqlClient.Base | Other) => sql.unsafe<{ a: number }>('select 1'); const tagged = (sql: SqlClient.Base) => sql<{ a: number }>\`select 1\`;`,
        },
    ],
    invalid: [
        {
            name: 'reports sql.unsafe with a row type argument on typed parameters, typed constants, and .use callbacks',
            code: `import { SqlClient } from 'effect/sql';\nconst select = (sql: SqlClient.SqlClient) => sql.unsafe<{ a: number }>('select 1');\nSqlClient.SqlClient.use((service) => service.unsafe<{ a: number }>('select 1'));\nconst sql: SqlClient.SqlClient = make();\nsql.unsafe<{ a: number }>('select 1');`,
            errors: [
                { messageId: 'asserted', line: 2 },
                { messageId: 'asserted', line: 3 },
                { messageId: 'asserted', line: 5 },
            ],
        },
        {
            name: 'reports row type assertions on yielded, aliased, Context.get, and Effect.all-destructured SqlClient instances',
            code: `import { Context, Effect } from 'effect';\nimport { SqlClient as Db } from 'effect/sql';\nEffect.gen(function* () { const client = yield* Db.SqlClient; const current = client; return current.unsafe<{ a: number }>('select 1'); });\nContext.get(context, Db.SqlClient).unsafe<{ a: number }>('select 1');\nEffect.gen(function* () { const [other, sql] = yield* Effect.all([Other, Db.SqlClient]); return sql.unsafe<{ a: number }>('select 1'); });\nEffect.gen(function* () { const { database: sql } = yield* Effect.all({ database: Db.SqlClient }); return sql.unsafe<{ a: number }>('select 1'); });`,
            errors: [
                { messageId: 'asserted', line: 3 },
                { messageId: 'asserted', line: 4 },
                { messageId: 'asserted', line: 5 },
                { messageId: 'asserted', line: 6 },
            ],
        },
        {
            name: 'reports row type assertions on intersection SqlClient.Base calls, Statement.statement, and safe.withoutTransforms chains',
            code: `import { SqlClient, Statement } from 'effect/sql';\nconst select = (sql: SqlClient.Base & Config, strings: TemplateStringsArray) => sql<{ a: number }>(strings);\nStatement.statement<{ a: number }>(acquire, compiler, strings, params, attributes, undefined);\nSqlClient.SqlClient.useSync((sql) => sql.safe.withoutTransforms().unsafe<{ a: number }>('select 1'));`,
            errors: [
                { messageId: 'asserted', line: 2 },
                { messageId: 'asserted', line: 3 },
                { messageId: 'asserted', line: 4 },
            ],
        },
        {
            name: 'reports row type assertions on driver-specific @effect/sql-* client imports',
            code: `import type { SqliteClient } from '@effect/sql-sqlite-node';\nimport type { SqliteClient as DirectSqliteClient } from '@effect/sql-sqlite-node/SqliteClient';\nconst a = (sql: SqliteClient.SqliteClient) => sql.unsafe<{ a: number }>('select 1');\nconst b = (sql: DirectSqliteClient) => sql.unsafe<{ a: number }>('select 1');`,
            errors: [
                { messageId: 'asserted', line: 3 },
                { messageId: 'asserted', line: 4 },
            ],
        },
    ],
});
