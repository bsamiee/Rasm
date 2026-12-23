import { testRule } from '#/test-rule';

// --- [TESTS] ---------------------------------------------------------------------------

testRule('no-asserted-row-type', {
    valid: [
        { name: 'accepts a statement without a row type', code: `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe('select 1');` },
        { name: 'accepts the object type as a row', code: `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<object>('select 1');` },
        { name: 'accepts SqlConnection.Row as a row', code: `import type { SqlClient, SqlConnection } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<SqlConnection.Row>('select 1');` },
        { name: 'accepts an open record of unknown columns as a row', code: `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<{ readonly [column: string]: unknown }>('select 1');` },
        { name: 'ignores a client of another package', code: `import type { SqlClient } from 'other'; const select = (sql: SqlClient.SqlClient) => sql.unsafe<{ a: number }>('select 1');` },
        { name: 'ignores a member named unsafe of another module', code: `import { Effect } from 'effect'; Effect.unsafe<{ a: number }>('select 1');` },
        { name: 'ignores a parameter that shadows the client', code: `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.SqlClient) => ((sql) => sql.unsafe<{ a: number }>('select 1'))(other);` },
        { name: 'ignores another receiver inside a use callback', code: `import { SqlClient } from 'effect/sql'; SqlClient.SqlClient.use((service) => other.unsafe<{ a: number }>('select 1'));` },
        { name: 'ignores a service parameter that is reassigned', code: `import { SqlClient } from 'effect/sql'; SqlClient.SqlClient.use((service) => { service = substitute; return service.unsafe<{ a: number }>('select 1'); });` },
        { name: 'ignores Statement of another package', code: `import { Statement } from 'other'; Statement.statement<{ a: number }>(acquire, compiler, strings, params, attributes, undefined);` },
        { name: 'ignores a receiver of a union type', code: `import type { SqlClient } from 'effect/sql'; const select = (sql: SqlClient.Base | Other) => sql.unsafe<{ a: number }>('select 1');` },
        { name: 'ignores a tagged template', code: `import type * as Sql from 'effect/sql'; const select = (sql: Sql.SqlClient.Base) => sql<{ a: number }>\`select 1\`;` },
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

testRule('no-unchecked-type-predicate', {
    valid: [
        { name: 'accepts a key as the witness', code: `const is = <K extends keyof Table>(key: K, value: unknown): value is Table[K] => test(key, value);` },
        { name: 'accepts an array as the witness', code: `const is = <A>(values: readonly A[], value: unknown): value is A => values.some((item) => Object.is(item, value));` },
        { name: 'accepts an array whose constraint names the type', code: `const is = <A, Items extends readonly A[]>(items: Items, value: unknown): value is A => items.some((item) => Object.is(item, value));` },
        { name: 'accepts an input that narrows', code: `const is = <A>(input: A | undefined): input is A => input !== undefined;` },
        { name: 'accepts a guard as the witness', code: `const is = <A>(value: unknown, check: (input: unknown) => input is A): value is A => check(value);` },
        { name: 'accepts an assertion as the witness', code: `function is<A>(value: unknown, check: (input: unknown) => asserts input is A): value is A { check(value); return true; }` },
        { name: 'accepts a typed this as the witness', code: `function is<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return this.test(input); }` },
        { name: 'accepts a type constrained to never', code: `const is = <A extends never>(value: unknown): value is A => false;` },
        { name: 'ignores an ambient function', code: `declare function is<A>(value: unknown): value is A;` },
    ],
    invalid: [
        {
            name: 'reports type predicates and assertion functions with no parameter witnessing the type parameter',
            code: `const a = <A>(value: unknown): value is A => value !== null;\nconst b = <A extends { name: string }>(value: unknown): value is A => value !== null;\nfunction check<A extends string>(value: unknown): asserts value is A { if (typeof value !== 'string') throw new Error(); }`,
            errors: [
                { messageId: 'unchecked', line: 1 },
                { messageId: 'unchecked', line: 2 },
                { messageId: 'unchecked', line: 3 },
            ],
        },
        {
            name: 'reports predicates whose witness parameter is unused, only used in a type query, erased by unknown, or void-discarded',
            code: `const unused = <A>(value: unknown, witness: readonly A[]): value is A => typeof value === 'string';\nfunction typeOnly<A>(value: unknown, witness: readonly A[]): value is A { type Witness = typeof witness; return typeof value === 'string'; }\nconst erased = <A>(value: unknown | A): value is A => typeof value === 'string';\nconst voided = <A>(value: unknown, items: readonly A[]): value is A => (void items, typeof value === 'string');`,
            errors: [
                { messageId: 'unchecked', line: 1 },
                { messageId: 'unchecked', line: 2 },
                { messageId: 'unchecked', line: 3 },
                { messageId: 'unchecked', line: 4 },
            ],
        },
        {
            name: 'reports predicates that only inspect array .length, discard a predicate witness call, or ignore a this witness',
            code: `const lengthOnly = <A>(value: unknown, items: readonly A[]): value is A => items.length > 0 && typeof value === 'string';\nconst readonlyLength = <A>(value: unknown, items: ReadonlyArray<A>): value is A => items.length > 0;\nconst ignoredCheck = <A>(value: unknown, check: (input: unknown) => input is A): value is A => { check(value); return true; };\nfunction unusedThis<A>(this: { test: (input: unknown) => input is A }, input: unknown): input is A { return typeof input === 'string'; }`,
            errors: [
                { messageId: 'unchecked', line: 1 },
                { messageId: 'unchecked', line: 2 },
                { messageId: 'unchecked', line: 3 },
                { messageId: 'unchecked', line: 4 },
            ],
        },
    ],
});
