import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Database } from '@rasm/database/database';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Table } from '@rasm/database/schema/table';
import { SqlDialect } from '@rasm/database/sql-dialect';
import { Effect, Equal, Formatter, Function, Layer, Logger, Option, Queue, References, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { SqlClient, SqlResolver, SqlSchema } from 'effect/sql';

// --- [TYPES] ---------------------------------------------------------------------------

const Current = Schema.Struct({ version: Schema.Literal(2), title: Schema.String, tags: Schema.Array(Schema.String) });
const Legacy = Schema.Struct({ version: Schema.Literal(1), name: Schema.String }).pipe(Schema.decodeTo(Current, { decode: SchemaGetter.transform(({ name }: { readonly name: string }) => ({ version: 2 as const, title: name, tags: [] })), encode: SchemaGetter.forbiddenEncoding }));
const docs = Table.make('docs', { id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Current) }, { previousSchemas: { payload: [Legacy.pipe(Schema.fromJsonString)] } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const rawRows = SqlSchema.findAll({ Request: Schema.Void, Result: Schema.Struct({ id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Schema.Json) }), execute: () => SqlClient.SqlClient.use((sql) => sql.withoutTransforms()`SELECT id, label, payload FROM docs ORDER BY id`) })(undefined);
const reporting = Effect.fnUntraced(function* <E>(query: Effect.Effect<unknown, E, SqlDialect<'writes'> | SqlClient.SqlClient>) {
    const annotations = yield* Queue.unbounded<unknown>();
    const result = yield* Effect.provide(query, Logger.layer([Logger.make(({ fiber }) => Queue.offerUnsafe(annotations, fiber.getRef(References.CurrentLogAnnotations)))]));
    return { result, reported: yield* Queue.clear(annotations) };
});

// --- [FIXTURES] ------------------------------------------------------------------------

const upgraded = { id: 'v1', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } } as const;
const current = { id: 'v2', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } } as const;
const selected = [upgraded, current] as const;
const legacy = { version: 1, name: 'Alpha' };
const invalid = { id: 'bad', label: 'broken', payload: { version: 99, junk: true } };
const unreadable = { table: 'docs', id: invalid.id };
const seedLegacy = Effect.fnUntraced(function* () {
    const sql = yield* SqlClient.SqlClient;
    yield* Database.make({ tables: [docs] }).reconcile();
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
    assert.isTrue(
        Equal.equals(
            original.rename((name) => String.camelToSnake(name)),
            snaked,
        ),
    );
    assert.strictEqual(snaked.name, 'user_profiles');
    assert.strictEqual(snaked.columns['planName']?.name, 'plan_name');
    assert.deepStrictEqual(original.jsonPaths(), ['$."plan"', '$."nested"."tier"']);
});

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('Table documents', (documents) => {
    const resolver = docs.resolver();
    documents.effect.each([
        { entry: 'select', query: docs.select({}, { order: ['id'] }), expected: selected, stored: selected, reported: [unreadable] },
        { entry: 'get', query: Effect.all({ legacy: docs.get({ id: 'v1' }), invalid: docs.get({ id: 'bad' }) }), expected: { legacy: Option.some(upgraded), invalid: Option.none() }, stored: selected, reported: [unreadable] },
        { entry: 'resolver', query: Effect.all([SqlResolver.request({ id: 'v1' }, resolver), SqlResolver.request({ id: 'v2' }, resolver)], { concurrency: 'unbounded' }), expected: selected, stored: [invalid, ...selected], reported: [] },
    ])(
        'updates the stored representation of rows read through $entry, and deletes and reports only a malformed row it reads',
        Effect.fnUntraced(function* ({ query, expected, stored, reported }) {
            yield* seedLegacy();
            assert.deepStrictEqual<unknown>({ ...(yield* reporting(query)), stored: yield* rawRows }, { result: expected, reported, stored });
        }),
    );

    documents.effect(
        'returns upgraded rows on update and delete without persisting separate document upgrades',
        Effect.fnUntraced(function* () {
            yield* seedLegacy();
            const updated = yield* docs.update({ id: 'v1' }, { label: 'renamed' });
            const storedAfterUpdate = yield* rawRows;
            const deleted = yield* reporting(docs.delete({ id: ['v1', 'bad'] }));
            const renamed = [{ ...upgraded, label: 'renamed' }];
            assert.deepStrictEqual<unknown>({ updated, storedAfterUpdate, deleted }, { updated: renamed, storedAfterUpdate: [invalid, { ...upgraded, label: 'renamed', payload: legacy }, current], deleted: { result: renamed, reported: [unreadable] } });
        }),
    );

    documents.effect.each([
        { read: 'stream', query: Stream.runCollect(docs.stream({}, { order: ['id'] })) },
        { read: 'select on an append-only dialect', query: docs.select({}, { order: ['id'] }).pipe(Effect.updateService(SqlDialect, Struct.omit(['writes']))) },
    ])(
        'upgrades documents in memory through $read without persisting or deleting stored rows',
        Effect.fnUntraced(function* ({ query }) {
            yield* seedLegacy();
            assert.deepStrictEqual<unknown>({ ...(yield* reporting(query)), stored: yield* rawRows }, { result: selected, reported: [unreadable], stored: [invalid, { ...upgraded, payload: legacy }, current] });
        }),
    );
});
