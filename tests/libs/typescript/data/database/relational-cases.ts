import { assert, type Vitest } from '@effect/vitest';
import { assertEquals, assertInstanceOf } from '@effect/vitest/utils';
import { Catalog } from '@rasm/database/catalog';
import { Engine } from '@rasm/database/engine';
import { ReconciliationError } from '@rasm/database/errors';
import { Column } from '@rasm/database/schema/column';
import { Table } from '@rasm/database/schema/table';
import { Array, BigDecimal, Cause, DateTime, Deferred, Effect, Fiber, Option, Order, Result, Schema, Stream, Struct } from 'effect';
import { SqlClient, SqlResolver } from 'effect/sql';

// --- [VALUES] --------------------------------------------------------------------------

const volume = 501;
const newest = 2;
const int64 = { minimum: -(2n ** 63n), maximum: 2n ** 63n - 1n };
const ids = ['01900000-0000-7000-8000-000000000000', '01900000-0000-7000-8000-000000000001', '01900000-0000-7000-8000-000000000002', '01900000-0000-7000-8000-000000000003'] as const;
const marks = { open: '[', close: ']' };

// --- [TYPES] ---------------------------------------------------------------------------

const Text = Schema.String.check(Schema.makeFilter((text) => text.isWellFormed() && !text.includes('\0'), { expected: 'well-formed text without U+0000' }));
const parents = Table.make('parents', { id: Schema.String, label: Schema.String });
const childReference = { references: [{ columns: ['parentId'], table: parents, onDelete: 'CASCADE' }] } as const;
const children = Table.make('children', { id: Schema.String, parentId: Schema.String, rank: Schema.Int }, childReference);
const annotated = Table.make('children', { ...children.schema.fields, note: Schema.NullOr(Schema.String) }, childReference);
const ranked = Table.make('children', { ...children.schema.fields, rank: Schema.Finite }, { ...childReference, retype: ['rank'] });
const annotatedParent = Table.make('parents', { ...parents.schema.fields, note: Schema.NullOr(Schema.String) });
const checkedParent = Table.make('parents', { ...parents.schema.fields, label: Schema.Literals(['Parent', 'Guardian']) }, { retype: ['label'] });
const authors = Table.make('authors', { id: Schema.String, favorite: Schema.NullOr(Schema.String) });
const books = Table.make('books', { id: Schema.String, authorId: Schema.String }, { references: [{ columns: ['authorId'], table: authors }] });
const readers = Table.make('authors', authors.schema.fields, { references: [{ columns: ['favorite'], table: books }] });
const values = Table.make('values', {
    id: Column.Uuid,
    count: Schema.BigIntFromString.check(Schema.isBetweenBigInt(int64)),
    amount: Schema.BigDecimalFromString,
    body: Schema.fromJsonString(Schema.Struct({ camelKey: Schema.Finite, label: Text })),
    bytes: Column.Bytes,
    at: Schema.DateFromString.check(Schema.isBetweenDate({ minimum: DateTime.toDateUtc(DateTime.makeUnsafe('0001-01-01T00:00:00.000Z')), maximum: DateTime.toDateUtc(DateTime.makeUnsafe('9999-12-31T23:59:59.999Z')) })),
    flag: Schema.BooleanFromBit,
    ratio: Schema.Finite,
    code: Text,
    note: Schema.OptionFromNullOr(Text),
});
const Generated = Schema.NonEmptyArray(Schema.Struct(Struct.omit(values.schema.fields, ['id']))).check(Schema.isMaxLength(ids.length));
const events = Table.make('events', { id: Schema.String, tenant: Schema.Int, at: Schema.DateTimeUtcFromString, kind: Schema.Literals(['view', 'buy']), note: Schema.NullOr(Schema.String) }, { indexes: [{ columns: ['tenant', 'at'] }] });
const pairs = Table.make('pairs', { parentId: Schema.String, childId: Schema.String, label: Schema.String }, { key: ['parentId', 'childId'] });
const accounts = Table.make(
    'accounts',
    { id: Column.Uuid, email: Schema.String.check(Schema.isAscii()), deletedAt: Schema.NullOr(Schema.DateTimeUtcFromString), profile: Schema.fromJsonString(Schema.Struct({ plan: Schema.String })), plan: Schema.String, active: Schema.BooleanFromBit },
    {
        generated: { plan: { from: 'profile', path: ['plan'] }, active: { where: { deletedAt: null } } },
        indexes: [
            { columns: [{ casefold: 'email' }], unique: true, where: { deletedAt: null } },
            { columns: ['plan'], include: ['email'] },
        ],
    },
);
const notes = Table.make('notes', { id: Schema.Int, title: Schema.String, body: Schema.String }, { search: { columns: ['title', 'body'], tokenizer: Table.Tokenizer.Words({ configuration: 'simple', filters: ['unaccent'], tokenize: 'unicode61 remove_diacritics 2' }) } });
const fragments = Table.make('fragments', notes.schema.fields, { search: { columns: ['title', 'body'], tokenizer: Table.Tokenizer.Trigram() } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const named = Effect.map((found: readonly { readonly id: string }[]) => found.map(Struct.get('id')));
const pending = (catalog: Catalog) => Effect.map(Catalog.plan(catalog), Struct.pick(['statements', 'concurrent']));

// --- [FIXTURES] ------------------------------------------------------------------------

const featured = Array.make(parents, children, accounts, events, notes, fragments, values);
const written = Array.make({ id: 1, title: 'Concrete shell', body: 'Thin vaults' }, { id: 2, title: 'Timber frame', body: 'Glulam beams' }, { id: 3, title: 'Café crème', body: 'Voûte mince' });
const searches = [
    { table: notes, text: 'vaults', titles: ['Concrete shell'] },
    { table: notes, text: '"vaults', titles: ['Concrete shell'] },
    { table: notes, text: 'cafe CREME', titles: ['Café crème'] },
    { table: notes, text: 'shell thin', titles: ['Concrete shell'] },
    { table: notes, text: 'vault', titles: [] },
    { table: fragments, text: 'lulam', titles: ['Timber frame'] },
    { table: fragments, text: 'am', titles: ['Timber frame'] },
    { table: fragments, text: 'é', titles: ['Café crème'] },
    { table: fragments, text: 'shell Thin', titles: [] },
    { table: fragments, text: '%', titles: [] },
    { table: fragments, text: '_', titles: [] },
];
const epoch = DateTime.makeUnsafe('2026-01-01T00:00:00.000Z');
const event = (id: string, tenant: number, seconds: number) => events.schema.make({ id, tenant, at: DateTime.add(epoch, { seconds }), kind: 'view', note: null });
const account = (id: string, email: string, deletedAt: DateTime.Utc | null) => ({ id, email, deletedAt, profile: { plan: 'pro' } });

// --- [TESTS] ---------------------------------------------------------------------------

const relationalCases = {
    register(it: Vitest.MethodsNonLive<Engine | SqlClient.SqlClient | typeof Engine.Writes.Identifier | typeof Engine.Search.Identifier>, dialect: { readonly fault: (error: unknown) => unknown; readonly unique: unknown; readonly reference: unknown; readonly isolated: number }) {
        it.effect(
            'writes and selects more rows than a statement takes parameters',
            Effect.fnUntraced(function* () {
                const batch = Array.makeBy(volume, (index) => event(`e${index}`, index % 3, index));
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                assert.sameDeepMembers([...(yield* Table.insert(events, batch))], batch);
                assert.deepStrictEqual(yield* Table.select(events, { id: Array.map(batch, Struct.get('id')) }, { order: ['at'] }), batch);
            }),
        );
        it.effect.each([
            { label: 'extend and retype a column to another storage type', extended: Array.make(parents, annotated), retyped: Array.make(parents, ranked), findings: [{ table: 'children', columns: ['rank'], reason: { _tag: 'Retype' } }], settled: [Array.make(parents, ranked)] },
            {
                label: 'extend and change only a column check',
                extended: Array.make(annotatedParent, children),
                retyped: Array.make(checkedParent, children),
                findings: [{ table: 'parents', columns: ['label'], reason: { _tag: 'Retype' } }],
                settled: [Array.make(annotatedParent, children), Array.make(checkedParent, children)],
            },
        ] as const)(
            'keeps rows and reaches a consistent schema when concurrent catalogs $label',
            Effect.fnUntraced(function* ({ extended, retyped, findings, settled }) {
                yield* Catalog.reconcile(Catalog.make({ tables: [parents, children] }));
                yield* Table.insert(parents, [{ id: 'p', label: 'Parent' }]);
                yield* Table.insert(children, [{ id: 'a', parentId: 'p', rank: 1 }]);
                const extend = Catalog.reconcile(Catalog.make({ tables: extended })).pipe(Effect.catchTag('ReconciliationError', (error) => Effect.sync(() => assert.deepStrictEqual(error.findings, findings))));
                yield* Effect.all([extend, Catalog.reconcile(Catalog.make({ tables: retyped }))], { concurrency: 'unbounded' });
                const plans = yield* Effect.forEach(settled, (tables) => Catalog.make({ tables }).pipe(pending, Effect.result));
                assert.deepInclude(plans, Result.succeed({ statements: [], concurrent: [] }));
                assert.deepStrictEqual({ parents: yield* Table.select(parents), children: yield* Table.select(children) }, { parents: [{ id: 'p', label: 'Parent' }], children: [{ id: 'a', parentId: 'p', rank: 1 }] });
            }),
        );
        it.effect(
            'maps camelCase fields to snake_case columns in every statement form',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [parents, children] }));
                yield* Engine.atomic([sql`INSERT INTO parents ${sql.insert({ id: 'p', label: 'Parent' })}`, sql`INSERT INTO children ${sql.insert({ id: 'a', parentId: 'p', rank: 1 })}`]);
                yield* sql`UPDATE children SET ${sql.update({ parentId: 'p', rank: 2 })} WHERE ${sql('parentId')} = ${'p'}`;
                assert.deepStrictEqual({ decoded: yield* Table.select(children, { parentId: ['p'] }), raw: yield* sql.withoutTransforms()`SELECT parent_id FROM children` }, { decoded: [{ id: 'a', parentId: 'p', rank: 2 }], raw: [{ parent_id: 'p' }] });
            }),
        );
        it.effect(
            'refuses a row whose reference has no target and deletes rows with the target they cascade from',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [parents, children] }));
                yield* Table.insert(parents, [{ id: 'p', label: 'Parent' }]);
                yield* Table.insert(children, [{ id: 'a', parentId: 'p', rank: 1 }]);
                const orphan = yield* Effect.flip(sql`INSERT INTO children ${sql.insert({ id: 'b', parentId: 'missing', rank: 2 })}`);
                yield* Table.remove(parents, { id: ['p'] });
                assert.deepStrictEqual({ fault: dialect.fault(orphan), children: yield* Table.select(children) }, { fault: dialect.reference, children: [] });
            }),
        );
        it.effect(
            'reconciles tables that reference each other and enforces both references',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                const catalog = Catalog.make({ tables: [readers, books] });
                yield* Catalog.reconcile(catalog);
                yield* Table.insert(readers, [{ id: 'a', favorite: null }]);
                yield* Table.insert(books, [{ id: 'b', authorId: 'a' }]);
                const faults = yield* Effect.forEach([sql`INSERT INTO books ${sql.insert({ id: 'c', authorId: 'missing' })}`, sql`UPDATE authors SET favorite = 'missing' WHERE id = 'a'`], (write) => write.pipe(Effect.flip, Effect.map(dialect.fault)));
                assert.deepStrictEqual({ faults, pending: yield* pending(catalog) }, { faults: [dialect.reference, dialect.reference], pending: { statements: [], concurrent: [] } });
            }),
        );
        it.effect(
            'plans nothing after reconciling references, partial, covering, and case-insensitive indexes, computed columns, and text search',
            Effect.fnUntraced(function* () {
                const catalog = Catalog.make({ tables: featured });
                yield* Catalog.reconcile(catalog);
                assert.deepStrictEqual({ pending: yield* pending(catalog), undeclared: yield* Catalog.reconcile(catalog) }, { pending: { statements: [], concurrent: [] }, undeclared: { tables: [], columns: [], indexes: [], references: [] } });
            }),
        );
        it.effect(
            'stores 64-bit integer limits, exact decimals, empty and full bytes, and astral code points',
            Effect.fnUntraced(function* () {
                const limits = Array.make(
                    {
                        id: ids[0],
                        count: int64.maximum,
                        amount: BigDecimal.fromStringUnsafe('12345678901234567890.123456789'),
                        body: { camelKey: Math.PI, label: '😀' },
                        bytes: Uint8Array.of(0, 0xff, 0),
                        at: DateTime.toDateUtc(DateTime.makeUnsafe('2026-10-17T12:00:00.123Z')),
                        flag: true,
                        ratio: -Number.MAX_VALUE,
                        code: '😀😀',
                        note: Option.some('kept'),
                    },
                    {
                        id: ids[1],
                        count: int64.minimum,
                        amount: BigDecimal.fromStringUnsafe('-0.000000000000000001'),
                        body: { camelKey: -Number.MIN_VALUE, label: '' },
                        bytes: new Uint8Array(),
                        at: DateTime.toDateUtc(DateTime.makeUnsafe('1969-07-20T20:17:40.500Z')),
                        flag: false,
                        ratio: Number.MIN_VALUE,
                        code: '',
                        note: Option.none(),
                    },
                );
                yield* Catalog.reconcile(Catalog.make({ tables: [values] }));
                yield* Table.insert(values, limits);
                assertEquals(yield* Table.select(values, { count: [int64.minimum, int64.maximum] }, { order: ['id'] }), limits);
            }),
        );
        it.effect.prop(
            'returns every generated row unchanged after insert',
            { generated: Generated },
            Effect.fnUntraced(function* ({ generated }) {
                const batch = Array.zipWith(generated, ids, (row, id) => ({ ...row, id }));
                yield* Catalog.reconcile(Catalog.make({ tables: [values] }));
                const inserted = yield* Table.insert(values, batch);
                const selected = yield* Table.select(values, { id: Array.map(batch, Struct.get('id')) });
                assertEquals({ inserted, selected }, { inserted: batch, selected: batch });
            }),
            { arbitrary: { runs: 12, concurrency: dialect.isolated } },
        );
        it.effect(
            'returns each offered row it inserted or changed with whether it was inserted, keeps named fields on update, and leaves equal rows unreturned',
            Effect.fnUntraced(function* () {
                const stays = event('a', 0, 1);
                const changes = event('b', 0, 2);
                const arrives = event('c', 1, 3);
                const changed = { ...changes, kind: 'buy' as const, at: DateTime.add(epoch, { days: 1 }) };
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                const first = yield* Table.upsert(events, [stays, changes]);
                const second = yield* Table.upsert(events, [stays, changed, arrives], 'at');
                const repeated = yield* Effect.flip(Table.upsert(events, [stays, stays]));
                assert.deepStrictEqual(
                    { first, second: Array.sortWith(second, ({ row }) => row.id, Order.String), repeated: repeated._tag, stored: yield* Table.select(events, { tenant: [0, 1] }, { order: ['id'] }) },
                    {
                        first: [
                            { row: stays, inserted: true },
                            { row: changes, inserted: true },
                        ],
                        second: [
                            { row: changed, inserted: false },
                            { row: arrives, inserted: true },
                        ],
                        repeated: 'SchemaError',
                        stored: [stays, { ...changes, kind: 'buy' }, arrives],
                    },
                );
            }),
        );
        it.effect(
            'ensures a missing row by inserting it and a stored row by returning it unchanged, once for a repeated key',
            Effect.fnUntraced(function* () {
                const kept = event('a', 0, 1);
                const added = event('b', 0, 2);
                const repeated = event('c', 1, 3);
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                yield* Table.insert(events, [kept]);
                assert.deepStrictEqual(yield* Table.ensure(events, [{ ...kept, kind: 'buy' }, added, repeated, repeated]), [kept, added, repeated]);
                assert.deepStrictEqual(yield* Table.select(events), [kept, added, repeated]);
            }),
        );
        it.effect(
            'selects by listed, excluded, and null values, ordered, limited, and newest per group',
            Effect.fnUntraced(function* () {
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                yield* Table.insert(events, [event('a', 0, 1), event('b', 0, 2), event('c', 0, 3), event('d', 1, 4), { ...event('e', 1, 5), kind: 'buy', note: 'kept' }, event('f', 2, 6), { ...event('g', 2, 7), kind: 'buy', note: 'other' }]);
                assert.deepStrictEqual(
                    yield* Effect.all({
                        listed: named(Table.select(events, { tenant: [0, 2], kind: ['view'] })),
                        excluded: named(Table.select(events, { tenant: { not: [0] } })),
                        absent: named(Table.select(events, { note: [null] }, { limit: newest })),
                        present: named(Table.select(events, { note: { not: [null] } })),
                        either: named(Table.select(events, { note: [null, 'kept'], tenant: [1] })),
                        neither: named(Table.select(events, { note: { not: [null, 'kept'] } })),
                        descending: named(Table.select(events, { tenant: [0] }, { order: [{ descending: 'at' }] })),
                        newest: named(Table.select(events, { tenant: [0, 1, 2] }, { order: [{ descending: 'at' }], limit: newest, per: 'tenant' })),
                    }),
                    { listed: ['a', 'b', 'c', 'f'], excluded: ['d', 'e', 'f', 'g'], absent: ['a', 'b'], present: ['e', 'g'], either: ['d', 'e'], neither: ['g'], descending: ['c', 'b', 'a'], newest: ['c', 'b', 'e', 'd', 'g', 'f'] },
                );
            }),
        );
        it.effect(
            'gets, updates, counts, checks existence, and refuses an empty update patch',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 0, 2), event('c', 1, 3), event('d', 1, 4), event('e', 2, 5));
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                yield* Table.insert(events, batch);
                const updated = yield* Table.update(events, { tenant: [1] }, { kind: 'buy', note: 'promoted' });
                const emptyPatch = yield* Effect.flip(Table.update(events, { id: ['a'] }, {}));
                assert.deepStrictEqual(
                    {
                        found: yield* Table.get(events, { id: 'c' }),
                        missing: yield* Table.get(events, { id: 'missing' }),
                        updated: Array.sortWith(updated, Struct.get('id'), Order.String).map(Struct.pick(['id', 'kind', 'note'])),
                        emptyPatch: emptyPatch._tag,
                        total: yield* Table.count(events),
                        bought: yield* Table.count(events, { kind: ['buy'] }),
                        exists: yield* Table.exists(events, { note: ['promoted'] }),
                        absent: yield* Table.exists(events, { id: ['missing'] }),
                    },
                    {
                        found: Option.some({ ...batch[2], kind: 'buy', note: 'promoted' }),
                        missing: Option.none(),
                        updated: [
                            { id: 'c', kind: 'buy', note: 'promoted' },
                            { id: 'd', kind: 'buy', note: 'promoted' },
                        ],
                        emptyPatch: 'SchemaError',
                        total: 5,
                        bought: 2,
                        exists: true,
                        absent: false,
                    },
                );
            }),
        );
        it.effect(
            'filters ranges, refuses an empty range, paginates with offset, and streams rows',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 0, 2), event('c', 1, 3), event('d', 1, 4), event('e', 2, 5));
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                yield* Table.insert(events, batch);
                const emptyRange = yield* Effect.flip(Table.select(events, { at: {} }));
                assert.deepStrictEqual(
                    {
                        emptyRange: emptyRange._tag,
                        gt: yield* named(Table.select(events, { at: { gt: DateTime.add(epoch, { seconds: 3 }) } }, { order: ['id'] })),
                        between: yield* named(Table.select(events, { at: { between: [DateTime.add(epoch, { seconds: 2 }), DateTime.add(epoch, { seconds: 4 })] } }, { order: ['id'] })),
                        bounded: yield* named(Table.select(events, { tenant: { gte: 1, lt: 2 } }, { order: ['id'] })),
                        paged: yield* named(Table.select(events, {}, { order: ['id'], limit: 2, offset: 1 })),
                        skipped: yield* named(Table.select(events, {}, { order: ['id'], offset: 3 })),
                        streamed: (yield* Stream.runCollect(Table.stream(events, {}, { order: ['id'], limit: 3 }))).map(Struct.get('id')),
                    },
                    { emptyRange: 'SchemaError', gt: ['d', 'e'], between: ['b', 'c', 'd'], bounded: ['c', 'd'], paged: ['b', 'c'], skipped: ['d', 'e'], streamed: ['a', 'b', 'c'] },
                );
            }),
        );
        it.effect(
            'refuses retiring a table an undeclared table still references',
            Effect.fnUntraced(function* () {
                yield* Catalog.reconcile(Catalog.make({ tables: [parents, children] }));
                const refused = yield* Effect.flip(Catalog.reconcile(Catalog.make({ tables: [events], retired: ['parents'] })));
                assertInstanceOf(refused, ReconciliationError);
                assert.deepStrictEqual(refused.findings, [{ table: 'children', columns: ['parent_id'], reason: { _tag: 'RetainedReference', target: 'parents' } }]);
            }),
        );
        it.effect(
            'batches concurrent single and composite camelCase key lookups through Table.resolver and fails missing keys with NoSuchElementError',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 1, 2));
                const composite = Array.make({ parentId: 'p1', childId: 'c1', label: 'one' }, { parentId: 'p1', childId: 'c2', label: 'distractor' }, { parentId: 'p2', childId: 'c2', label: 'two' });
                yield* Catalog.reconcile(Catalog.make({ tables: [events, pairs] }));
                yield* Table.insert(events, batch);
                yield* Table.insert(pairs, composite);
                const resolver = Table.resolver(events);
                const pairResolver = Table.resolver(pairs);
                assert.deepStrictEqual(
                    yield* Effect.all(
                        {
                            first: SqlResolver.request({ id: 'a' }, resolver),
                            second: SqlResolver.request({ id: 'b' }, resolver),
                            missing: Effect.flip(SqlResolver.request({ id: 'missing' }, resolver)).pipe(Effect.map(Struct.get('_tag'))),
                            pairDirect: Table.get(pairs, { parentId: 'p1', childId: 'c1' }),
                            pairOne: SqlResolver.request({ parentId: 'p1', childId: 'c1' }, pairResolver),
                            pairTwo: SqlResolver.request({ parentId: 'p2', childId: 'c2' }, pairResolver),
                            pairMissing: Effect.flip(SqlResolver.request({ parentId: 'p2', childId: 'c1' }, pairResolver)).pipe(Effect.map(Struct.get('_tag'))),
                        },
                        { concurrency: 'unbounded' },
                    ),
                    { first: batch[0], second: batch[1], missing: 'NoSuchElementError', pairDirect: Option.some(composite[0]), pairOne: composite[0], pairTwo: composite[2], pairMissing: 'NoSuchElementError' },
                );
            }),
        );
        it.effect(
            'removes matching rows and returns them',
            Effect.fnUntraced(function* () {
                const batch = Array.make(event('a', 0, 1), event('b', 1, 2), event('c', 0, 3));
                yield* Catalog.reconcile(Catalog.make({ tables: [events] }));
                yield* Table.insert(events, batch);
                const removed = yield* Table.remove(events, { tenant: [0] });
                assert.deepStrictEqual({ removed: Array.sortWith(removed, Struct.get('id'), Order.String), stored: yield* Table.select(events, { tenant: [0, 1] }) }, { removed: [batch[0], batch[2]], stored: [batch[1]] });
            }),
        );
        it.effect(
            'keeps one live account per email ignoring ASCII case and computes columns from JSON and predicates',
            Effect.fnUntraced(function* () {
                yield* Catalog.reconcile(Catalog.make({ tables: [accounts] }));
                yield* Table.insert(accounts, [account(ids[0], 'A@example.com', epoch), account(ids[1], 'a@example.com', null)]);
                const duplicate = yield* Effect.flip(Table.insert(accounts, [account(ids[2], 'A@EXAMPLE.COM', null)]));
                assert.deepStrictEqual(
                    { fault: dialect.fault(duplicate), stored: (yield* Table.select(accounts, { plan: ['pro'] }, { order: ['id'] })).map(Struct.pick(['email', 'plan', 'active'])) },
                    {
                        fault: dialect.unique,
                        stored: [
                            { email: 'A@example.com', plan: 'pro', active: false },
                            { email: 'a@example.com', plan: 'pro', active: true },
                        ],
                    },
                );
            }),
        );
        it.effect.each(searches)(
            'finds $titles for $text',
            Effect.fnUntraced(function* ({ table, text, titles }) {
                yield* Catalog.reconcile(Catalog.make({ tables: [notes, fragments] }));
                yield* Table.insert(table, written);
                assert.deepStrictEqual(yield* Table.search(table, { text, limit: written.length }).pipe(Effect.map(Array.map(({ row }) => row.title))), titles);
            }),
        );
        it.effect(
            'marks each matched word and fragment in its own column and follows updates',
            Effect.fnUntraced(function* () {
                const sql = yield* SqlClient.SqlClient;
                yield* Catalog.reconcile(Catalog.make({ tables: [notes, fragments] }));
                yield* Table.insert(notes, written);
                yield* Table.insert(fragments, written);
                const highlights = yield* Effect.all({ words: Effect.map(Table.search(notes, { text: 'cafe CREME', limit: written.length, marks }), Array.map(Struct.get('highlight'))), fragments: Effect.map(Table.search(fragments, { text: 'lulam', limit: written.length, marks }), Array.map(Struct.get('highlight'))) });
                yield* sql`UPDATE notes SET body = 'Steel cables' WHERE id = 1`;
                const followed = yield* Effect.forEach(['vaults', 'steel'], (text) => Table.search(notes, { text, limit: written.length }).pipe(Effect.map(Array.map(({ row }) => row.title))));
                assert.deepStrictEqual({ highlights, followed }, { highlights: { words: [Option.some({ title: '[Café] [crème]', body: 'Voûte mince' })], fragments: [Option.some({ title: 'Timber frame', body: 'G[lulam] beams' })] }, followed: [[], ['Concrete shell']] });
            }),
        );
        it.effect(
            'highlights short trigram queries and returns no matches for empty or whitespace queries',
            Effect.fnUntraced(function* () {
                yield* Catalog.reconcile(Catalog.make({ tables: [notes, fragments] }));
                yield* Table.insert(notes, written);
                yield* Table.insert(fragments, written);
                const results = yield* Effect.all({
                    shortMarked: Effect.map(Table.search(fragments, { text: 'am', limit: written.length, marks }), Array.map(Struct.get('highlight'))),
                    emptyWords: Table.search(notes, { text: '', limit: written.length, marks }),
                    blankWords: Table.search(notes, { text: '   ', limit: written.length, marks }),
                    emptyTrigram: Table.search(fragments, { text: '', limit: written.length, marks }),
                    blankTrigram: Table.search(fragments, { text: '   ', limit: written.length, marks }),
                });
                assert.deepStrictEqual(results, { shortMarked: [Option.some({ title: 'Timber fr[am]e', body: 'Glul[am] be[am]s' })], emptyWords: [], blankWords: [], emptyTrigram: [], blankTrigram: [] });
            }),
        );
    },

    watchCommit: Effect.gen(function* () {
        const watched = Table.make('watched', { id: Schema.String, title: Schema.String });
        const sql = yield* SqlClient.SqlClient;
        yield* Catalog.reconcile(Catalog.make({ tables: [watched] }));
        const seen = yield* Deferred.make<void>();
        const watcher = yield* Table.watch(watched, {}, { order: ['id'] }).pipe(
            Stream.tap(() => Deferred.succeed(seen, undefined)),
            Stream.take(2),
            Stream.runCollect,
            Effect.forkChild,
        );
        yield* Deferred.await(seen);
        const rolled = { id: 'rolled', title: 'Aborted' };
        const aborted = yield* sql
            .withTransaction(
                Table.insert(watched, [rolled]).pipe(
                    Effect.andThen(Table.select(watched)),
                    Effect.tap((rows) => Effect.sync(() => assert.deepStrictEqual(rows, [rolled]))),
                    Effect.andThen(Effect.fail(new Cause.IllegalArgumentError('abort'))),
                ),
            )
            .pipe(Effect.flip);
        const committed = { id: 'kept', title: 'Committed' };
        yield* sql.withTransaction(Table.insert(watched, [committed]));
        assert.deepStrictEqual({ aborted: aborted._tag, snapshots: yield* Fiber.join(watcher) }, { aborted: 'IllegalArgumentError', snapshots: [[], [committed]] });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { relationalCases };
