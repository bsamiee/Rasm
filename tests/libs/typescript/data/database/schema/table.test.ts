import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Database } from '@rasm/database/database';
import { SqliteNode } from '@rasm/database/dialects/sqlite/node';
import { Table } from '@rasm/database/schema/table';
import { SqlDialect } from '@rasm/database/sql-dialect';
import { Array, Effect, FileSystem, Formatter, Layer, Logger, Option, Queue, Record, Ref, References, Result, Schema, SchemaGetter, Stream, String, Struct } from 'effect';
import { SqlClient, SqlResolver, SqlSchema, Statement } from 'effect/sql';

// --- [TYPES] ---------------------------------------------------------------------------

const Current = Schema.Struct({ version: Schema.Literal(2), title: Schema.String, tags: Schema.Array(Schema.String) });
const Earlier = Schema.Struct({ version: Schema.Literal(1), name: Schema.String }).pipe(Schema.decodeTo(Current, { decode: SchemaGetter.transform(({ name }: { readonly name: string }) => ({ version: 2 as const, title: name, tags: [] })), encode: SchemaGetter.forbiddenEncoding }));
const fields = { id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Current) };
const previousSchemas = { payload: [Earlier.pipe(Schema.fromJsonString)] };
const docs = Table.make('docs', fields, { previousSchemas, unreadable: 'omit' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const insertDocument = ({ id, label, payload }: { readonly id: string; readonly label: string; readonly payload: unknown }) => SqlClient.SqlClient.use((sql) => sql`INSERT INTO docs (id, label, payload) VALUES (${id}, ${label}, ${Formatter.formatJson(payload)})`);
const rawRows = SqlSchema.findAll({ Request: Schema.Void, Result: Schema.Struct({ id: Schema.String, label: Schema.String, payload: Schema.fromJsonString(Schema.Json) }), execute: () => SqlClient.SqlClient.use((sql) => sql.withoutTransforms()`SELECT id, label, payload FROM docs ORDER BY id`) })(undefined);
const withReportedRows = Effect.fnUntraced(function* <A, E, R>(query: Effect.Effect<A, E, R>) {
    const lines = yield* Queue.unbounded<unknown>();
    const result = yield* Effect.provide(Effect.result(query), Layer.merge(Logger.layer([Logger.make(({ logLevel, fiber }) => Queue.offerUnsafe(lines, [logLevel, fiber.getRef(References.CurrentLogAnnotations)]))]), Layer.succeed(References.MinimumLogLevel, 'Debug')));
    return { result: Result.mapError(result, () => 'refused'), reported: yield* Queue.clear(lines) };
});

// --- [FIXTURES] ------------------------------------------------------------------------

const newer = { id: 'a', label: 'next', payload: { version: 3, blocks: [] } };
const current = { id: 'b', label: 'now', payload: { version: 2, title: 'Beta', tags: ['live'] } } as const;
const earlier = { id: 'c', label: 'old', payload: { version: 1, name: 'Alpha' } };
const upgraded = { id: 'c', label: 'old', payload: { version: 2, title: 'Alpha', tags: [] } } as const;
const other = { id: 'd', label: 'old', payload: { version: 1, name: 'Gamma' } };
const rewritten = { ...other, payload: { version: 2, title: 'Rewritten', tags: [] } };
const releases = [newer, current, earlier, other];
const readable = [current, upgraded, { ...other, payload: { version: 2, title: 'Gamma', tags: [] } }];
const unread = ['Info', { table: 'docs', id: newer.id }];
const reads = Record.map({ omit: { unreadable: 'omit' }, delete: { unreadable: 'delete' }, fail: {} } as const, (option) => {
    const table = Table.make('docs', fields, { previousSchemas, ...option });
    const resolver = table.resolver();
    return {
        select: table.select({}, { order: ['id'] }),
        get: Effect.map(
            Effect.forEach(releases, ({ id }) => table.get({ id }), { concurrency: 'unbounded' }),
            Array.getSomes,
        ),
        resolver: Effect.map(
            Effect.forEach(releases, ({ id }) => Effect.catchNoSuchElement(SqlResolver.request({ id }, resolver)), { concurrency: 'unbounded' }),
            Array.getSomes,
        ),
    };
});
const states = Array.cartesian(
    ['select', 'get', 'resolver'] as const,
    [
        { label: 'keeps a row of a later release and stores earlier documents anew', policy: 'omit', file: 'writable', result: Result.succeed(readable), reported: [unread], stored: [newer, ...readable] },
        { label: 'deletes a row of a later release where the table asks for it', policy: 'delete', file: 'writable', result: Result.succeed(readable), reported: [unread], stored: readable },
        { label: 'fails on a row of a later release and changes nothing', policy: 'fail', file: 'writable', result: Result.fail('refused'), reported: [], stored: releases },
        { label: 'answers from a file it may not write', policy: 'delete', file: 'readonly', result: Result.succeed(readable), reported: [unread, ['Debug', { table: 'docs' }]], stored: releases },
        { label: 'keeps what another connection writes after the read', policy: 'omit', file: 'changed', result: Result.succeed(readable), reported: [unread], stored: [newer, current, { ...upgraded, label: 'edited' }, rewritten] },
    ] as const,
).map(([entry, state]) => ({ entry, ...state }));

// --- [TESTS] ---------------------------------------------------------------------------

it('states each name of a table as its driver stores it, columns in their order, and the paths of its computed columns', () => {
    const profiles = Table.make(
        'userProfiles',
        { id: Schema.String, body: Schema.fromJsonString(Schema.Struct({ plan: Schema.String, nested: Schema.Struct({ tier: Schema.String }) })), planName: Schema.String, tierName: Schema.String },
        { generated: { planName: { from: 'body', path: ['plan'] }, tierName: { from: 'body', path: ['nested', 'tier'] } }, indexes: [{ columns: ['planName'], include: ['tierName'], where: { tierName: 'pro' } }], previousNames: { planName: 'planLabel' }, retired: ['oldPlan'] },
    );
    const members = Table.make('teamMembers', { id: Schema.String, profileId: Schema.String }, { references: [{ columns: ['profileId'], table: profiles }] });
    const stored = profiles.define(String.camelToSnake);
    assert.deepStrictEqual(
        { name: stored.name, columns: stored.columns.map(Struct.pick(['name', 'renamedFrom'])), indexes: stored.indexes.map(Struct.pick(['parts', 'include', 'where'])), retired: stored.retired.columns, paths: profiles.jsonPaths(), linked: members.define(String.camelToSnake).references },
        {
            name: 'user_profiles',
            columns: [
                { name: 'id', renamedFrom: Option.none() },
                { name: 'body', renamedFrom: Option.none() },
                { name: 'plan_name', renamedFrom: Option.some('plan_label') },
                { name: 'tier_name', renamedFrom: Option.none() },
            ],
            indexes: [{ parts: ['plan_name'], include: ['tier_name'], where: [{ column: 'tier_name', negated: false, values: Option.some(['pro']) }] }],
            retired: ['old_plan'],
            paths: ['$."plan"', '$."nested"."tier"'],
            linked: [{ columns: ['profile_id'], target: 'user_profiles', key: ['id'], onDelete: 'NO ACTION' }],
        },
    );
});

it.layer(layer)('Table documents of three releases', (released) => {
    released.effect.each(states)(
        '$label, through $entry',
        Effect.fnUntraced(function* ({ entry, policy, file, result, reported, stored }) {
            const filename = join(yield* FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped()), 'docs.sqlite');
            const writer = yield* Layer.build(SqliteNode.layer({ filename }));
            yield* Effect.provideContext(Effect.andThen(Database.make({ tables: [docs] }).reconcile(), Effect.forEach(releases, insertDocument)), writer);
            const pending = yield* Ref.make(file === 'changed');
            const meanwhile = Effect.provideContext(
                SqlClient.SqlClient.use((sql) => Effect.andThen(sql`UPDATE docs SET label = 'edited' WHERE id = ${earlier.id}`, sql`UPDATE docs SET payload = ${Formatter.formatJson(rewritten.payload)} WHERE id = ${rewritten.id}`)),
                writer,
            );
            const reader = file === 'readonly' ? yield* Layer.build(SqliteNode.layer({ filename, readonly: true })) : yield* Layer.build(SqliteNode.layer({ filename }));
            const read = yield* reads[policy][entry].pipe(
                Effect.provideContext(reader),
                Effect.provideService(Statement.CurrentTransformer, (statement) => Effect.as(statement.compile()[0].startsWith('UPDATE') ? Effect.flatMap(Ref.getAndSet(pending, false), (due) => Effect.when(Effect.orDie(meanwhile), Effect.succeed(due))) : Effect.void, statement)),
                withReportedRows,
            );
            assert.deepStrictEqual<unknown>({ ...read, stored: yield* Effect.provideContext(rawRows, writer) }, { result, reported, stored });
        }),
    );
});

it.layer(SqliteNode.layer({ filename: ':memory:' }).pipe(Layer.provide(layer)), { buildPerTest: true, excludeTestServices: true })('Table documents', (documents) => {
    const seeded = Effect.andThen(Database.make({ tables: [docs] }).reconcile(), Effect.forEach(releases, insertDocument));

    documents.effect(
        'returns upgraded rows on update and delete without storing them anew',
        Effect.fnUntraced(function* () {
            yield* seeded;
            const updated = yield* docs.update({ id: earlier.id }, { label: 'renamed' });
            const afterUpdate = yield* rawRows;
            const deleted = yield* withReportedRows(docs.delete({ id: [earlier.id, newer.id] }));
            const renamed = { ...upgraded, label: 'renamed' };
            assert.deepStrictEqual<unknown>({ updated, afterUpdate, deleted }, { updated: [renamed], afterUpdate: [newer, current, { ...earlier, label: 'renamed' }, other], deleted: { result: Result.succeed([renamed]), reported: [unread] } });
        }),
    );

    documents.effect.each([
        { read: 'a stream', query: Stream.runCollect(docs.stream({}, { order: ['id'] })) },
        { read: 'a dialect that only appends', query: docs.select({}, { order: ['id'] }).pipe(Effect.updateService(SqlDialect, Struct.omit(['writes']))) },
    ])(
        'upgrades documents in memory through $read, and changes no stored row',
        Effect.fnUntraced(function* ({ query }) {
            yield* seeded;
            assert.deepStrictEqual<unknown>({ ...(yield* withReportedRows(query)), stored: yield* rawRows }, { result: Result.succeed(readable), reported: [unread], stored: releases });
        }),
    );
});
