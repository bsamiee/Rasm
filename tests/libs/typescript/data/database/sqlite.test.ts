import { layer as services } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { sqliteNodeEngine } from '@rasm/database/sqlite-node';
import { Table } from '@rasm/database/table';
import { Duration, Effect, FileSystem, Function, Layer, Predicate, Schema } from 'effect';
import { SqlError } from 'effect/sql';
import { pending, reconciling } from '#/reconciling';
import { type Relational, rows } from '#/rows';
import { storage, tables } from '#/storage.sqlite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const store: Relational = { tables, fault: (error) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'errcode') ? error.reason.cause.errcode : error), check: 275, unique: 2067, reference: 787, command: Function.identity, isolated: 4 };

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('_cf_records', { id: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(sqliteNodeEngine({ filename: ':memory:' }).pipe(Layer.provide(services)), { buildPerTest: true, excludeTestServices: true })('sqlite', (it) => {
    reconciling(it, store);
    rows(it, store);
    storage(it, store);
    it.effect(
        'reopens a database file with its rows and a table named under the prefix D1 reserves',
        Effect.fnUntraced(function* () {
            const filename = yield* FileSystem.FileSystem.use((fs) => fs.makeTempFileScoped({ suffix: '.sqlite' }));
            const catalog = Catalog.make({ tables: [records] });
            const opened = Catalog.layer(catalog, sqliteNodeEngine({ filename }));
            yield* Table.insert(records, [{ id: 'saved' }]).pipe(Effect.provide(opened));
            assert.deepStrictEqual(yield* Effect.all({ rows: Table.select(records, { id: ['saved'] }), pending: pending(catalog) }).pipe(Effect.provide(Layer.fresh(opened))), {
                rows: [{ id: 'saved' }],
                pending: { statements: [], concurrent: [] },
            });
        }, Effect.provide(services)),
    );
    it.effect(
        'hashes equivalent catalogs identically regardless of table, column, or retired ordering',
        Effect.fnUntraced(function* () {
            const positive = Schema.BigIntFromString.check(Schema.isGreaterThanBigInt(0n), Schema.isLessThanBigInt(100n));
            const reversedBounds = Schema.BigIntFromString.check(Schema.isLessThanBigInt(100n), Schema.isGreaterThanBigInt(0n));
            const second = Table.make('notes', { id: Schema.String, body: Schema.String });
            const firstA = Table.make(
                'events',
                { id: Schema.String, noteId: Schema.String, otherId: Schema.String, amount: positive, status: Schema.Literals(['a', 'b']), at: Schema.DateFromString, active: Schema.BooleanFromBit },
                {
                    generated: { active: { where: { status: ['a', 'b'], id: ['x'] } } },
                    indexes: [
                        { columns: ['status'], unique: true, where: { status: ['a', 'b'], id: ['x'] } },
                        { columns: ['status'], where: { id: ['y'] } },
                    ],
                    references: [
                        { columns: ['noteId'], table: second },
                        { columns: ['otherId'], table: second },
                    ],
                    search: { columns: ['status'], tokenizer: { configuration: 'english', filters: ['unaccent'], tokenize: 'unicode61' } },
                    retired: ['legacy_a', 'legacy_b'],
                    retiredIndexes: [['b'], ['a']],
                    mergeTree: { expires: { column: 'at', after: '1 hour' }, codecs: { amount: ['Delta', 'ZSTD'], at: ['DoubleDelta', 'ZSTD'] } },
                },
            );
            const firstB = Table.make(
                'events',
                { active: Schema.BooleanFromBit, at: Schema.DateFromString, status: Schema.Literals(['b', 'a']), amount: reversedBounds, otherId: Schema.String, noteId: Schema.String, id: Schema.String },
                {
                    generated: { active: { where: { id: ['x'], status: ['b', 'a'] } } },
                    indexes: [
                        { columns: ['status'], where: { id: ['y'] } },
                        { columns: ['status'], unique: true, where: { id: ['x'], status: ['b', 'a'] } },
                    ],
                    references: [
                        { columns: ['otherId'], table: second },
                        { columns: ['noteId'], table: second },
                    ],
                    search: { columns: ['status'], tokenizer: { tokenize: 'unicode61', filters: ['unaccent'], configuration: 'english' } },
                    retired: ['legacy_b', 'legacy_a'],
                    retiredIndexes: [['a'], ['b']],
                    mergeTree: { expires: { column: 'at', after: Duration.nanos(3_600_000_000_000n) }, codecs: { at: ['DoubleDelta', 'ZSTD'], amount: ['Delta', 'ZSTD'] } },
                },
            );
            const ordered = Catalog.make({ tables: [firstA, second], retired: ['old_a', 'old_b'], reader: 'ro', timeouts: { lock: '1 second', transaction: '1 minute' } });
            const reordered = Catalog.make({ tables: [second, firstB], retired: ['old_b', 'old_a'], reader: 'ro', timeouts: { lock: Duration.seconds(5), transaction: Duration.minutes(2) } });
            const changed = Catalog.make({ tables: [firstA, second], retired: ['old_a', 'old_b'], reader: 'other' });
            const [left, right, distinct] = yield* Effect.all([Catalog.digest(ordered), Catalog.digest(reordered), Catalog.digest(changed)]);
            assert.strictEqual(left, right);
            assert.notStrictEqual(left, distinct);
        }),
    );
});
