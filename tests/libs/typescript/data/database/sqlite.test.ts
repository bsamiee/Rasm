import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Table } from '@rasm/database/schema/table';
import { Cause, Config, Deferred, Duration, Effect, Equal, Fiber, FileSystem, Function, Layer, Predicate, Schema, Stream } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';
import { Sqlite } from '#/storage.sqlite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const store = { tables: Sqlite.tables, fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'errcode') ? error.reason.cause.errcode : error), check: 275, unique: 2067, reference: 787, command: Function.identity, isolated: 4 };

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('_cf_records', { id: Schema.String });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('sqlite', (methods) => {
    Store.reconciling(methods, store);
    Relational.rows(methods, store);
    Relational.searching(methods);
    Sqlite.storage(methods, store);

    methods.effect(
        'reopens a database file in a created folder with its rows and a table named under the prefix D1 reserves',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const filename = join(folder, 'nested', 'store.sqlite');
            const missingDir = join(folder, 'uncreated');
            const catalog = Catalog.make({ tables: [records] });
            const opened = Catalog.layer(catalog, SqliteNode.layer({ filename }));
            yield* Table.insert(records, [{ id: 'saved' }]).pipe(Effect.provide(opened));
            const readonlyFailed = yield* SqliteNode.layer({ filename: join(missingDir, 'ro.sqlite'), readonly: true }).pipe(Layer.build, Effect.flip);
            const missingCreated = yield* FileSystem.FileSystem.use((fs) => fs.exists(missingDir));
            const readonlyRows = yield* Table.select(records, { id: ['saved'] }).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename, readonly: true }))));
            assert.deepStrictEqual<unknown>(
                {
                    ...(yield* Effect.all({ rows: Table.select(records, { id: ['saved'] }), pending: Store.pending(catalog) }).pipe(Effect.provide(Layer.fresh(opened)))),
                    readonlyRows,
                    readonlyError: readonlyFailed._tag,
                    missingCreated,
                    tableEqual: Equal.equals(records.rename(Function.identity), records),
                },
                {
                    rows: [{ id: 'saved' }],
                    pending: { statements: [], concurrent: [] },
                    readonlyRows: [{ id: 'saved' }],
                    readonlyError: 'SqlError',
                    missingCreated: false,
                    tableEqual: true,
                },
            );
        }, Effect.provide(layer)),
    );

    methods.effect(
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

    methods.effect(
        'opens URI and unnamed databases via SqliteNode.layerConfig and defers Table.watch invalidation until commit',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const catalog = Catalog.make({ tables: [records] });
            yield* Catalog.reconcile(catalog);
            const firstSeen = yield* Deferred.make<void>();
            const watcher = yield* Effect.forkChild(
                Table.watch(records, {}, { order: ['id'] }).pipe(
                    Stream.tap(() => Deferred.succeed(firstSeen, undefined)),
                    Stream.take(2),
                    Stream.runCollect,
                ),
            );
            yield* Deferred.await(firstSeen);
            const rolled = yield* Effect.flip(sql.withTransaction(Effect.andThen(Table.insert(records, [{ id: 'rolled' }]), Effect.fail(new Cause.IllegalArgumentError('abort')))));
            yield* sql.withTransaction(Table.insert(records, [{ id: 'kept' }]));
            const snapshots = yield* Fiber.join(watcher);
            const tempOpened = yield* Table.insert(records, [{ id: 'tmp' }]).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layerConfig(Config.all({ filename: Config.succeed('') })))));
            const uriOpened = yield* Table.insert(records, [{ id: 'uri' }]).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename: 'file:sqlite_node_uri?mode=memory&cache=shared' }))));
            assert.deepStrictEqual<unknown>({ rolled: rolled._tag, snapshots, tempOpened, uriOpened }, { rolled: 'IllegalArgumentError', snapshots: [[], [{ id: 'kept' }]], tempOpened: [{ id: 'tmp' }], uriOpened: [{ id: 'uri' }] });
        }, Effect.provide(layer)),
    );
});
