import { layer } from '@effect/platform-node/NodeServices';
import { assert, it, type Vitest } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { Pglite } from '@rasm/database/dialects/postgres/pglite';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Context, Effect, Formatter, Layer, Option, Schema, SchemaGetter, Stream, Struct } from 'effect';
import { SqlClient, SqlResolver } from 'effect/sql';
import { Store } from '#/reconciling';

// --- [MODELS] --------------------------------------------------------------------------

const Current = Schema.Struct({ version: Schema.Literal(2), title: Schema.String, tags: Schema.Array(Schema.String) });
const Legacy = Schema.Struct({ version: Schema.Literal(1), name: Schema.String }).pipe(
    Schema.decodeTo(Current, {
        decode: SchemaGetter.transform(({ name }: { readonly name: string }) => ({ version: 2 as const, title: name, tags: [] })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const docs = Table.make('docs', { id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Current) }, { documents: { payload: [Legacy.pipe(Schema.fromJsonString)] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const rawRows = SqlClient.SqlClient.use((sql) => sql.withoutTransforms()`SELECT id, label, payload FROM docs ORDER BY id`);

const seedLegacy = Effect.fnUntraced(function* () {
    const sql = yield* SqlClient.SqlClient;
    yield* Catalog.reconcile(Store.declared([docs]));
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${'v1'}, ${'old'}, ${Formatter.formatJson({ version: 1, name: 'Alpha' })})`;
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${'v2'}, ${'now'}, ${Formatter.formatJson({ version: 2, title: 'Beta', tags: ['live'] })})`;
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${'bad'}, ${'broken'}, ${Formatter.formatJson({ version: 99, junk: true })})`;
});

const parsePayload = (raw: unknown) => (typeof raw === 'string' ? Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(raw) : raw);

const documentSuite = (methods: Vitest.MethodsNonLive<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier>) => {
    methods.effect(
        'upgrades legacy documents on select, persists them, and deletes unparseable rows',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const selected = yield* Table.select(docs, {}, { order: ['id'] });
            const stored = yield* rawRows;
            assert.deepStrictEqual(selected, [
                { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } },
                { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } },
            ]);
            assert.deepStrictEqual(
                stored.map((row) => ({ id: row['id'], payload: parsePayload(row['payload']) })),
                [
                    { id: 'v1', payload: { version: 2, title: 'Alpha', tags: [] } },
                    { id: 'v2', payload: { version: 2, title: 'Beta', tags: ['live'] } },
                ],
            );
        }),
    );

    methods.effect(
        'upgrades legacy rows and retires unparseable rows through Table.get',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const gotV1 = yield* Table.get(docs, { id: 'v1' });
            const gotBad = yield* Table.get(docs, { id: 'bad' });
            const stored = yield* rawRows;
            assert.deepStrictEqual(gotV1, Option.some({ id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } }));
            assert.deepStrictEqual(gotBad, Option.none());
            assert.deepStrictEqual(stored.map(Struct.get('id')), ['v1', 'v2']);
            assert.deepStrictEqual(parsePayload(stored[0]?.['payload']), { version: 2, title: 'Alpha', tags: [] });
        }),
    );
    methods.effect(
        'upgrades and persists a legacy row when requested directly through Table.resolver',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const resolver = Table.resolver(docs);
            const [legacy, current] = yield* Effect.all([SqlResolver.request({ id: 'v1' }, resolver), SqlResolver.request({ id: 'v2' }, resolver)], { concurrency: 'unbounded' });
            const stored = yield* rawRows;
            assert.deepStrictEqual(
                [legacy, current],
                [
                    { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } },
                    { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } },
                ],
            );
            assert.deepStrictEqual(parsePayload(stored.find((row) => row['id'] === 'v1')?.['payload']), { version: 2, title: 'Alpha', tags: [] });
        }),
    );

    methods.effect(
        'returns upgraded rows on update and remove without persisting separate document upgrades',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const updated = yield* Table.update(docs, { id: ['v1'] }, { label: 'renamed' });
            const storedAfterUpdate = yield* rawRows;
            const removed = yield* Table.remove(docs, { id: ['v1', 'bad'] });
            assert.deepStrictEqual(updated, [{ id: 'v1', label: 'renamed', payload: { version: 2, title: 'Alpha', tags: [] } }]);
            assert.deepStrictEqual(parsePayload(storedAfterUpdate.find((row) => row['id'] === 'v1')?.['payload']), { version: 1, name: 'Alpha' });
            assert.deepStrictEqual(removed, [{ id: 'v1', label: 'renamed', payload: { version: 2, title: 'Alpha', tags: [] } }]);
        }),
    );

    methods.effect(
        'streams upgraded documents and skips unparseable rows without mutating storage',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const streamed = yield* Stream.runCollect(Table.stream(docs, {}, { order: ['id'] }));
            const stored = yield* rawRows;
            assert.deepStrictEqual(streamed, [
                { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } },
                { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } },
            ]);
            assert.deepStrictEqual(stored.map(Struct.get('id')), ['bad', 'v1', 'v2']);
            assert.deepStrictEqual(parsePayload(stored.find((row) => row['id'] === 'v1')?.['payload']), { version: 1, name: 'Alpha' });
        }),
    );

    methods.effect(
        'upgrades in memory without persisting when Engine.Writes is absent (append-only engine)',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const selected = yield* Table.select(docs, {}, { order: ['id'] }).pipe(Effect.updateContext((context: Context.Context<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier>) => Context.omit(Engine.Writes)(context)));
            const stored = yield* rawRows;
            assert.deepStrictEqual(selected, [
                { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } },
                { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } },
            ]);
            assert.deepStrictEqual(stored.map(Struct.get('id')), ['bad', 'v1', 'v2']);
            assert.deepStrictEqual(parsePayload(stored.find((row) => row['id'] === 'v1')?.['payload']), { version: 1, name: 'Alpha' });
        }),
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('documents (sqlite)', documentSuite);

it.layer(Pglite.layer({}), { buildPerTest: true, excludeTestServices: true })('documents (pglite)', documentSuite);
