import { assert, layer } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { Table } from '@rasm/database/schema/table';
import { Array, Cause, Config, Deferred, Duration, Effect, Fiber, Function, Option, Predicate, Schema, Stream, Struct } from 'effect';
import { SqlClient, SqlError } from 'effect/sql';
import { Store } from '#/reconciling';
import { Relational } from '#/rows';

// --- [CONSTANTS] -----------------------------------------------------------------------

const store = {
    tables: SqlClient.SqlClient.use((sql) => Effect.map(sql`SELECT c.relname AS name FROM pg_class c WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind = 'r' ORDER BY c.relname`, Array.map(Struct.get('name')))),
    fault: (error: unknown) => (SqlError.isSqlError(error) && Predicate.hasProperty(error.reason.cause, 'code') ? error.reason.cause.code : error),
    check: '23514',
    unique: '23505',
    reference: '23503',
    command: Function.identity,
    isolated: 1,
};

// --- [MODELS] --------------------------------------------------------------------------

const lookups = Table.make('lookups', { id: Schema.String, label: Schema.String });
const scores = Table.make('scores', { id: Schema.String, score: Schema.Finite });
const counted = Table.make('scores', { id: Schema.String, score: Schema.Int }, { retype: ['score'] });
const handles = Table.make('handles', { id: Schema.String, handle: Schema.String }, { indexes: [{ columns: [{ casefold: 'handle' }], unique: true }] });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Pglite.layer({}), { buildPerTest: true, excludeTestServices: true })('pglite', (it) => {
    Store.reconciling(it, store);
    Relational.rows(it, store);
    Relational.searching(it);

    it.effect(
        'enforces Unicode casefold, validates retyped columns, defers Table.watch invalidation, opens via Pglite.layerConfig, and rejects non-finite timestamptz',
        Effect.fnUntraced(function* () {
            const sql = yield* SqlClient.SqlClient;
            yield* Catalog.reconcile(Store.declared([lookups, scores, handles]));
            yield* Table.insert(handles, [{ id: 'a', handle: 'straße' }]);
            const duplicateHandle = yield* Effect.flip(Table.insert(handles, [{ id: 'b', handle: 'STRASSE' }]));
            yield* Table.insert(scores, [{ id: 's', score: 1 }]);
            yield* Catalog.reconcile(Store.declared([lookups, counted, handles]));
            const firstSeen = yield* Deferred.make<void>();
            const watcher = yield* Effect.forkChild(
                Table.watch(lookups, {}, { order: ['id'] }).pipe(
                    Stream.tap(() => Deferred.succeed(firstSeen, undefined)),
                    Stream.take(2),
                    Stream.runCollect,
                ),
            );
            yield* Deferred.await(firstSeen);
            const rolled = yield* Effect.flip(sql.withTransaction(Effect.andThen(Table.insert(lookups, [{ id: 'rolled', label: 'No' }]), Effect.fail(new Cause.IllegalArgumentError('abort')))));
            const kept = Array.make({ id: 'a', label: 'First' }, { id: 'b', label: 'Second' });
            yield* sql.withTransaction(Table.insert(lookups, kept));
            const snapshots = yield* Fiber.join(watcher).pipe(Effect.timeoutOption(Duration.seconds(2)));
            const infinite = yield* Effect.flip(sql`SELECT 'infinity'::timestamptz AS at`);
            const fromConfig = yield* Effect.andThen(Catalog.reconcile(Store.declared([lookups])), Table.insert(lookups, [{ id: 'c', label: 'Cfg' }])).pipe(Effect.provide(Pglite.layerConfig(Config.all({ relaxedDurability: Config.succeed(true) }))));
            assert.deepStrictEqual(
                {
                    duplicateHandle: store.fault(duplicateHandle),
                    retyped: yield* Table.select(counted),
                    retypedPending: yield* Store.pending(Store.declared([lookups, counted, handles])),
                    rolled: rolled._tag,
                    snapshots,
                    infinite: infinite._tag,
                    fromConfig,
                },
                {
                    duplicateHandle: '23505',
                    retyped: [{ id: 's', score: 1 }],
                    retypedPending: { statements: [], concurrent: [] },
                    rolled: 'IllegalArgumentError',
                    snapshots: Option.some([[], kept]),
                    infinite: 'SqlError',
                    fromConfig: [{ id: 'c', label: 'Cfg' }],
                },
            );
        }),
    );
});
