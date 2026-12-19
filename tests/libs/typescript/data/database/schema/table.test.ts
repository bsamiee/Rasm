import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Catalog } from '@rasm/database/catalog';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Engine } from '@rasm/database/engine';
import { Table } from '@rasm/database/schema/table';
import { Context, Effect, Equal, Formatter, Function, Layer, Option, Schema, SchemaGetter, Stream, String } from 'effect';
import { SqlClient, SqlResolver, SqlSchema } from 'effect/sql';

// --- [CONSTANTS] -----------------------------------------------------------------------

const upgraded = { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } } as const;
const current = { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } } as const;
const selected = [upgraded, current] as const;
const legacy = { version: 1, name: 'Alpha' };
const invalid = { id: 'bad', label: 'broken', payload: { version: 99, junk: true } };

// --- [MODELS] --------------------------------------------------------------------------

const Current = Schema.Struct({ version: Schema.Literal(2), title: Schema.String, tags: Schema.Array(Schema.String) });
const Legacy = Schema.Struct({ version: Schema.Literal(1), name: Schema.String }).pipe(Schema.decodeTo(Current, { decode: SchemaGetter.transform(({ name }: { readonly name: string }) => ({ version: 2 as const, title: name, tags: [] })), encode: SchemaGetter.forbiddenEncoding }));
const docs = Table.make('docs', { id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Current) }, { documents: { payload: [Legacy.pipe(Schema.fromJsonString)] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const rawRows = SqlSchema.findAll({ Request: Schema.Void, Result: Schema.Struct({ id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Schema.Json) }), execute: () => SqlClient.SqlClient.use((sql) => sql.withoutTransforms()`SELECT id, label, payload FROM docs ORDER BY id`) })(undefined);

const seedLegacy = Effect.fnUntraced(function* () {
    const sql = yield* SqlClient.SqlClient;
    yield* Catalog.reconcile(Catalog.make({ tables: [docs] }));
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${upgraded.id}, ${upgraded.label}, ${Formatter.formatJson(legacy)}), (${current.id}, ${current.label}, ${Formatter.formatJson(current.payload)})`;
    yield* sql`INSERT INTO docs (id, label, payload) VALUES (${invalid.id}, ${invalid.label}, ${Formatter.formatJson(invalid.payload)})`;
});

// --- [TESTS] ---------------------------------------------------------------------------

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

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('Table documents', (documents) => {
    const resolver = Table.resolver(docs);
    documents.effect.each([
        { entry: 'select', query: Table.select(docs, {}, { order: ['id'] }), expected: selected, stored: selected },
        { entry: 'get', query: Effect.all({ legacy: Table.get(docs, { id: 'v1' }), invalid: Table.get(docs, { id: 'bad' }) }), expected: { legacy: Option.some(upgraded), invalid: Option.none() }, stored: selected },
        { entry: 'resolver', query: Effect.all([SqlResolver.request({ id: 'v1' }, resolver), SqlResolver.request({ id: 'v2' }, resolver)], { concurrency: 'unbounded' }), expected: selected, stored: [invalid, ...selected] },
    ])(
        'updates the stored representation of rows read through $entry and retires only a malformed row it reads',
        Effect.fnUntraced(function* ({ query, expected, stored }) {
            yield* seedLegacy();
            assert.deepStrictEqual({ result: yield* query, stored: yield* rawRows }, { result: expected, stored });
        }),
    );

    documents.effect(
        'returns upgraded rows on update and remove without persisting separate document upgrades',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const updated = yield* Table.update(docs, { id: ['v1'] }, { label: 'renamed' });
            const storedAfterUpdate = yield* rawRows;
            const removed = yield* Table.remove(docs, { id: ['v1', 'bad'] });
            const renamed = [{ ...upgraded, label: 'renamed' }];
            assert.deepStrictEqual(updated, renamed);
            assert.deepStrictEqual(storedAfterUpdate, [invalid, { ...upgraded, label: 'renamed', payload: legacy }, current]);
            assert.deepStrictEqual(removed, renamed);
        }),
    );

    documents.effect.each([
        { read: 'stream', query: Stream.runCollect(Table.stream(docs, {}, { order: ['id'] })) },
        { read: 'select on an append-only engine', query: Table.select(docs, {}, { order: ['id'] }).pipe(Effect.updateContext((context: Context.Context<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier>) => Context.omit(Engine.Writes)(context))) },
    ])(
        'upgrades documents in memory through $read without persisting or deleting stored rows',
        Effect.fnUntraced(function* ({ query }) {
            yield* seedLegacy();
            assert.deepStrictEqual({ selected: yield* query, stored: yield* rawRows }, { selected, stored: [invalid, { ...upgraded, payload: legacy }, current] });
        }),
    );
});
