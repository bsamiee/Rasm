import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Context, Effect, Equal, Formatter, Function, Layer, Option, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { SqlClient, SqlResolver } from 'effect/sql';
import { Store } from '#/reconciliation-cases';

// --- [CONSTANTS] -----------------------------------------------------------------------

const upgraded = { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } } as const;
const current = { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } } as const;
const selected = [upgraded, current] as const;
const legacy = { version: 1, name: 'Alpha' };

// --- [MODELS] --------------------------------------------------------------------------

const Current = Schema.Struct({ version: Schema.Literal(2), title: Schema.String, tags: Schema.Array(Schema.String) });
const Legacy = Schema.Struct({ version: Schema.Literal(1), name: Schema.String }).pipe(Schema.decodeTo(Current, { decode: SchemaGetter.transform(({ name }: { readonly name: string }) => ({ version: 2 as const, title: name, tags: [] })), encode: SchemaGetter.forbiddenEncoding }));
const docs = Table.make('docs', { id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Current) }, { documents: { payload: [Legacy.pipe(Schema.fromJsonString)] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const rawRows = SqlClient.SqlClient.use((sql) => sql.withoutTransforms()`SELECT id, label, payload FROM docs ORDER BY id`);

const seedLegacy = Effect.fnUntraced(function* () {
    const sql = yield* SqlClient.SqlClient;
    yield* Catalog.reconcile(Store.declared([docs]));
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${upgraded.id}, ${upgraded.label}, ${Formatter.formatJson(legacy)}), (${current.id}, ${current.label}, ${Formatter.formatJson(current.payload)})`;
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${'bad'}, ${'broken'}, ${Formatter.formatJson({ version: 99, junk: true })})`;
});

const parsePayload = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Unknown));

// --- [COMPOSITION] ---------------------------------------------------------------------

it('renames tables and columns consistently, leaves them unchanged under an identity transform, and exposes jsonPaths', () => {
    const original = Table.make(
        'userProfiles',
        { id: Schema.String, body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String, nested: Schema.Struct({ tier: Schema.String }) })), planName: Schema.String, tierName: Schema.String },
        { generated: { planName: { from: 'body', path: ['plan'] }, tierName: { from: 'body', path: ['nested', 'tier'] } } },
    );
    const snaked = original.rename(String.camelToSnake);
    assert.isTrue(Equal.equals(original.rename(Function.identity), original));
    assert.strictEqual(snaked.name, 'user_profiles');
    assert.strictEqual(snaked.columns['planName']?.name, 'plan_name');
    assert.deepStrictEqual(original.jsonPaths(), ['$."plan"', '$."nested"."tier"']);
});

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('documents', (methods) => {
    methods.effect(
        'upgrades legacy documents on select, persists them, and deletes unparseable rows',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const rows = yield* Table.select(docs, {}, { order: ['id'] });
            const stored = yield* rawRows;
            assert.deepStrictEqual(rows, [...selected]);
            assert.deepStrictEqual(
                stored.map((row) => ({ id: row['id'], payload: parsePayload(row['payload']) })),
                selected.map(Struct.pick(['id', 'payload'])),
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
            assert.deepStrictEqual(gotV1, Option.some(upgraded));
            assert.deepStrictEqual(gotBad, Option.none());
            assert.deepStrictEqual(stored.map(Struct.get('id')), ['v1', 'v2']);
            assert.deepStrictEqual(parsePayload(stored[0]?.['payload']), upgraded.payload);
        }),
    );
    methods.effect(
        'upgrades and persists a legacy row when requested directly through Table.resolver',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const resolver = Table.resolver(docs);
            const rows = yield* Effect.all([SqlResolver.request({ id: 'v1' }, resolver), SqlResolver.request({ id: 'v2' }, resolver)], { concurrency: 'unbounded' });
            const stored = yield* rawRows;
            assert.deepStrictEqual(rows, [...selected]);
            assert.deepStrictEqual(parsePayload(stored.find((row) => row['id'] === 'v1')?.['payload']), upgraded.payload);
        }),
    );

    methods.effect(
        'returns upgraded rows on update and remove without persisting separate document upgrades',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const updated = yield* Table.update(docs, { id: ['v1'] }, { label: 'renamed' });
            const storedAfterUpdate = yield* rawRows;
            const removed = yield* Table.remove(docs, { id: ['v1', 'bad'] });
            const renamed = [{ ...upgraded, label: 'renamed' }];
            assert.deepStrictEqual(updated, renamed);
            assert.deepStrictEqual(parsePayload(storedAfterUpdate.find((row) => row['id'] === 'v1')?.['payload']), legacy);
            assert.deepStrictEqual(removed, renamed);
        }),
    );

    methods.effect.each([
        { read: 'stream', query: Stream.runCollect(Table.stream(docs, {}, { order: ['id'] })) },
        { read: 'select on an append-only engine', query: Table.select(docs, {}, { order: ['id'] }).pipe(Effect.updateContext((context: Context.Context<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier>) => Context.omit(Engine.Writes)(context))) },
    ])(
        'upgrades documents in memory through $read without persisting or deleting stored rows',
        Effect.fnUntraced(function* ({ query }) {
            yield* seedLegacy();
            const rows = yield* query;
            const stored = yield* rawRows;
            assert.deepStrictEqual(rows, [...selected]);
            assert.deepStrictEqual(stored.map(Struct.get('id')), ['bad', 'v1', 'v2']);
            assert.deepStrictEqual(parsePayload(stored.find((row) => row['id'] === 'v1')?.['payload']), legacy);
        }),
    );
});
