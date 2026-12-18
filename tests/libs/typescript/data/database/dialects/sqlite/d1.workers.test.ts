import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { D1 } from '@rasm/database/dialects/sqlite/d1';
import { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { reset } from 'cloudflare:test';
import { env } from 'cloudflare:workers';
import { Array, Effect, Function, Layer, Number, Predicate, Ref, Result, Schema } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { Store } from '#/reconciliation-cases';
import { Relational } from '#/relational-cases';
import { Sqlite } from '#/sqlite-storage-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const failed = /(?<kind>CHECK|UNIQUE) constraint failed/v;
const parent = { id: 'p', label: 'Parent' };
const second = { id: 'q', label: 'Second' };
const written = Array.make(parent, second);
const interrupted = SqlError.SqlError.make({ reason: SqlError.UnknownError.make({ cause: new Error('interrupted DDL') }) });

// --- [MODELS] --------------------------------------------------------------------------

const people = Table.make('people', { id: Schema.String, label: Schema.String });
const persons = Table.make('persons', { id: Schema.String, title: Schema.String }, { renamedFrom: 'people', renamed: { title: 'label' } });
const ranked = Table.make('people', { id: Schema.String, label: Schema.Literals(['Parent', 'Guardian']) }, { retype: ['label'] });
const entries = Table.make('entries', { id: Schema.String });

// --- [OPERATIONS] ----------------------------------------------------------------------

const fault = (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'message') && Predicate.isString(error.reason.cause.message) ? failed.exec(error.reason.cause.message)?.groups?.['kind'] : error);
const seeded = Effect.andThen(Catalog.reconcile(Store.declared([people])), Table.insert(people, written));
const schema = SqlClient.SqlClient.use((sql) => sql`SELECT type, name, sql FROM sqlite_schema ORDER BY name`);

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(D1.layer({ db: env.DB }).pipe(Layer.provide(Layer.effectDiscard(Effect.promise(reset)))), { buildPerTest: true, excludeTestServices: true })('d1', (it) => {
    it.effect(
        'renames a table and its column keeping rows',
        Effect.fnUntraced(function* () {
            yield* seeded;
            yield* Catalog.reconcile(Store.declared([persons]));
            assert.deepStrictEqual(
                { tables: yield* Sqlite.tables, stored: yield* Store.stored('persons') },
                {
                    tables: ['persons'],
                    stored: [
                        { id: 'p', title: 'Parent' },
                        { id: 'q', title: 'Second' },
                    ],
                },
            );
        }),
    );

    it.effect(
        'keeps a table, its definition, and its rows when the rebuild a retype needs fails on a stored row',
        Effect.fnUntraced(function* () {
            yield* seeded;
            const before = yield* schema;
            const refused = yield* Effect.flip(Catalog.reconcile(Store.declared([ranked])));
            assert.deepStrictEqual({ refused: fault(refused), schema: yield* schema, stored: yield* Store.stored('people') }, { refused: 'CHECK', schema: before, stored: written });
        }),
    );

    it.effect(
        'writes none of a statement batch whose last statement fails',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([people]));
            const refused = yield* Effect.flip(Engine.atomic([sql`INSERT INTO people ${sql.insert(parent)}`, sql`INSERT INTO people ${sql.insert(second)}`, sql`INSERT INTO people ${sql.insert({ ...second, label: 'Repeated' })}`]));
            assert.deepStrictEqual({ refused: fault(refused), stored: yield* Store.stored('people') }, { refused: 'UNIQUE', stored: [] });
        }),
    );

    it.effect(
        'reconciles references, partial, covering, and case-insensitive indexes, computed columns, and text search in the SQLite of workerd with nothing left to plan',
        Effect.fnUntraced(function* () {
            const catalog = Store.declared(Relational.featured);
            yield* Catalog.reconcile(catalog);
            assert.deepStrictEqual(yield* Store.pending(catalog), { statements: [], concurrent: [] });
        }),
    );

    it.effect.each([
        { label: 'commits a strict subset before failing', completed: 1, attempts: 2, tables: ['entries', 'people'], result: Result.succeed({ tables: [], columns: [], indexes: [], references: [] }) },
        { label: 'fails without committing anything', completed: 0, attempts: 1, tables: [], result: Result.fail(interrupted) },
    ] as const)(
        'retries only after a nontransactional execution $label',
        Effect.fnUntraced(function* ({ completed, attempts, tables, result: expected }) {
            const sql = yield* SqlClient.SqlClient;
            const count = yield* Ref.make(0);
            const catalog = Store.declared([people, entries]);
            const result = yield* Catalog.reconcile(catalog).pipe(
                Effect.updateService(Engine, (engine) => ({
                    ...engine,
                    execute: (statements) =>
                        count.pipe(
                            Ref.getAndUpdate(Number.increment),
                            Effect.flatMap((attempt) => (attempt === 0 ? Effect.forEach(Array.take(statements, completed), Function.identity, { discard: true }).pipe(Effect.andThen(Effect.fail(interrupted))) : sql.batch(statements))),
                        ),
                })),
                Effect.result,
            );
            assert.deepStrictEqual({ result, attempts: yield* Ref.get(count), tables: yield* Sqlite.tables }, { result: expected, attempts, tables });
        }),
    );
});
