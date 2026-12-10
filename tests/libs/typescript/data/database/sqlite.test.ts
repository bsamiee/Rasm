import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Table } from '@rasm/database/schema/table';
import { Cause, Config, Deferred, Effect, Fiber, FileSystem, Function, Layer, Predicate, Schema, Stream } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';
import { Sqlite } from '#/storage.sqlite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const store = { tables: Sqlite.tables, fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'errcode') ? error.reason.cause.errcode : error), check: 275, unique: 2067, reference: 787, command: Function.identity, isolated: 4 };

// --- [MODELS] --------------------------------------------------------------------------

const records = Table.make('_cf_records', { id: Schema.String });
const articles = Table.make('articles', { id: Schema.Int, title: Schema.String }, { search: { columns: ['title'], tokenizer: 'trigram' } });
const stories = Table.make('stories', articles.schema.fields, { renamedFrom: 'articles', search: { columns: ['title'], tokenizer: 'trigram' } });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('sqlite', (methods) => {
    Store.reconciling(methods, store);
    Relational.rows(methods, store);
    Relational.searching(methods);
    Sqlite.storage(methods, store);

    methods.effect(
        'reopens a database file in a created folder with its rows and allows _cf_-prefixed tables',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const filename = join(folder, 'nested', 'store.sqlite');
            const catalog = Catalog.make({ tables: [records] });
            const opened = Catalog.layer(catalog, SqliteNode.layer({ filename }));
            yield* Table.insert(records, [{ id: 'saved' }]).pipe(Effect.provide(opened));
            assert.deepStrictEqual(yield* Effect.all({ rows: Table.select(records, { id: ['saved'] }), pending: Store.pending(catalog) }).pipe(Effect.provide(Layer.fresh(opened))), { rows: [{ id: 'saved' }], pending: { statements: [], concurrent: [] } });
        }, Effect.provide(layer)),
    );

    methods.effect(
        'configures an opened writable database file for incremental vacuum and normal synchronous writes',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const pragmas = yield* SqlClient.SqlClient.use((sql) => Effect.all({ vacuum: sql`PRAGMA auto_vacuum`, synchronous: sql`PRAGMA synchronous` })).pipe(Effect.provide(Catalog.layer(Store.declared([records]), SqliteNode.layer({ filename: join(folder, 'store.sqlite') }))));
            assert.deepStrictEqual(pragmas, { vacuum: [{ autoVacuum: 2 }], synchronous: [{ synchronous: 1 }] });
        }, Effect.provide(layer)),
    );

    methods.effect(
        'moves the fulltext index on table rename and removes its virtual table and triggers on retirement',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            const row = { id: 1, title: 'Glulam frame' };
            yield* Catalog.reconcile(Store.declared([articles]));
            yield* Table.insert(articles, [row]);
            yield* Catalog.reconcile(Store.declared([stories]));
            const renamed = yield* sql`SELECT name FROM sqlite_schema WHERE name GLOB 'articles_fts*' ORDER BY name`;
            const found = yield* Table.search(stories, { text: 'glulam', limit: 1 });
            yield* Catalog.reconcile(Store.declared([records], ['stories']));
            assert.deepStrictEqual({ renamed, found: found.map(({ row: matched }) => matched), retired: yield* sql`SELECT name FROM sqlite_schema WHERE name GLOB 'stories_fts*' ORDER BY name` }, { renamed: [], found: [row], retired: [] });
        }),
    );

    methods.effect(
        'refuses readonly open on a missing directory without creating it and reads existing files readonly',
        Effect.fnUntraced(function* () {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const filename = join(folder, 'nested', 'store.sqlite');
            const missingDir = join(folder, 'uncreated');
            const catalog = Catalog.make({ tables: [records] });
            yield* Table.insert(records, [{ id: 'saved' }]).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename }))));
            const readonlyFailed = yield* SqliteNode.layer({ filename: join(missingDir, 'ro.sqlite'), readonly: true }).pipe(Layer.build, Effect.flip);
            const missingCreated = yield* FileSystem.FileSystem.use((fs) => fs.exists(missingDir));
            const readonlyRows = yield* Table.select(records, { id: ['saved'] }).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename, readonly: true }))));
            assert.deepStrictEqual({ readonlyRows, readonlyError: readonlyFailed._tag, missingCreated }, { readonlyRows: [{ id: 'saved' }], readonlyError: 'SqlError', missingCreated: false });
        }, Effect.provide(layer)),
    );

    methods.effect(
        'defers Table.watch invalidation until commit and ignores rolled-back transactions',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Catalog.make({ tables: [records] }));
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
            assert.deepStrictEqual({ rolled: rolled._tag, snapshots: yield* Fiber.join(watcher) }, { rolled: 'IllegalArgumentError', snapshots: [[], [{ id: 'kept' }]] });
        }),
    );

    methods.effect(
        'opens unnamed and URI databases via SqliteNode.layerConfig and SqliteNode.layer',
        Effect.fnUntraced(function* () {
            const catalog = Catalog.make({ tables: [records] });
            const tempOpened = yield* Table.insert(records, [{ id: 'tmp' }]).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layerConfig(Config.all({ filename: Config.succeed('') })))));
            const uriOpened = yield* Table.insert(records, [{ id: 'uri' }]).pipe(Effect.provide(Catalog.layer(catalog, SqliteNode.layer({ filename: 'file:sqlite_node_uri?mode=memory&cache=shared' }))));
            assert.deepStrictEqual({ tempOpened, uriOpened }, { tempOpened: [{ id: 'tmp' }], uriOpened: [{ id: 'uri' }] });
        }, Effect.provide(layer)),
    );
});
